import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/wav_cleanup_fixtures.dart';

/// A single device-row delete must be confirmed first, must spell out the
/// irreversible loss when there is no local copy, and must only ever delete
/// through [RecorderController.deleteDeviceFileConfirmed] (ACK / fresh list),
/// never by dropping the row optimistically.
///
/// The "local copy exists" promise is exact: only a byte-exact `.opus` (or a
/// duration-exact `.wav`) may silence the warning. A 2-byte WAV stub, a 20-byte
/// WAV stub, a 159 B truncated `.opus` and a length-equal `.opus.bin` are all
/// "尚未保存到本地".
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));

  Finder deleteButton(String tooltip) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == tooltip,
  );

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    int deviceCount = 1,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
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
    await tester.tap(find.text('设备端 ($deviceCount)'));
    await tester.pumpAndSettle();
  }

  testWidgets('single device delete asks first and warns when no local copy', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _SingleDeleteController(file.fileId)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsOneWidget);
    expect(find.textContaining('尚未保存到本地，删除后无法恢复'), findsOneWidget);
    expect(c.calls, isEmpty, reason: 'opening the dialog must not delete');

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsNothing);
    expect(c.calls, isEmpty);
    expect(deviceRow(file.fileId), findsOneWidget);

    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(c.calls, [file.fileId]);
    expect(find.text('已删除设备端录音'), findsOneWidget);
    // The row survives the tap: only the confirmed delete (ACK or refreshed
    // list) may change the inventory, so the UI must not hide it by itself.
    expect(deviceRow(file.fileId), findsOneWidget);
    expect(c.files.map((f) => f.fileId), [file.fileId]);
  });

  testWidgets('single device delete warns when the local copy is only a '
      '2-byte WAV stub', (tester) async {
    final file = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    // Widget tests run under fake async: real I/O that returns a Future can
    // hang `pumpAndSettle`, so use the synchronous file API here.
    final dir = Directory.systemTemp.createTempSync('device_delete_local_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    // Exists and is non-empty, but cannot describe the 160 ms recording: this
    // is not a saved recording, so the dialog must not promise one.
    final wav = File(p.join(dir.path, '${file.fileId}.wav'));
    wav.writeAsBytesSync(const [0, 0]);
    final c = _SingleDeleteController(file.fileId)
      ..connected = true
      ..files = [file]
      ..localPathsByFileId[file.fileId] = wav.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsOneWidget);
    expect(find.textContaining('尚未保存到本地，删除后无法恢复'), findsOneWidget);
    expect(find.textContaining('本地已保存副本'), findsNothing);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.calls, isEmpty);
  });

  // The dialog's "本地已保存副本" promise is the exact rule from the delete
  // path: `.opus` length must equal the manifest payload; `.wav` must parse to
  // the manifest duration; `.opus.bin` is always a raw fallback, never a copy.
  for (final variant
      in <({String name, String suffix, List<int> bytes, bool saved})>[
        (
          name: 'a byte-exact .opus',
          suffix: '.opus',
          bytes: List<int>.filled(160, 0xAA),
          saved: true,
        ),
        (
          name: 'a 159 B truncated .opus',
          suffix: '.opus',
          bytes: List<int>.filled(159, 0xAA),
          saved: false,
        ),
        (
          name: 'a 20-byte WAV stub',
          suffix: '.wav',
          bytes: _wavStub(20),
          saved: false,
        ),
        (
          name: 'a length-equal .opus.bin',
          suffix: '.opus.bin',
          bytes: List<int>.filled(160, 0xAA),
          saved: false,
        ),
      ]) {
    testWidgets('single delete treats ${variant.name} as '
        '${variant.saved ? 'a saved copy' : 'missing'}', (tester) async {
      // One list unit = 20 ms = one 160 B payload frame.
      final file = OfflineFileEntry(fileId: 1700000110, sizeBytes: 20);
      final dir = _tempDir('device_delete_exact_');
      final local = File(p.join(dir.path, '${file.fileId}${variant.suffix}'))
        ..writeAsBytesSync(variant.bytes);
      final c = _SingleDeleteController(file.fileId)
        ..connected = true
        ..files = [file]
        ..localPathsByFileId[file.fileId] = local.path;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      await tester.tap(find.byTooltip('在设备上删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除这个设备端录音？'), findsOneWidget);
      if (variant.saved) {
        expect(find.textContaining('本地已保存副本'), findsOneWidget);
        expect(find.textContaining('尚未保存到本地'), findsNothing);
      } else {
        expect(find.textContaining('尚未保存到本地，删除后无法恢复'), findsOneWidget);
        expect(find.textContaining('本地已保存副本'), findsNothing);
      }

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(c.calls, isEmpty);
    });
  }

  testWidgets('single delete re-reads a repaired WAV instead of a cached '
      'verdict', (tester) async {
    final file = OfflineFileEntry(fileId: 1700000120, sizeBytes: 20);
    final dir = _tempDir('device_delete_fresh_');
    final valid = wavForOpus(opusFrameBytes);
    final path = p.join(dir.path, '${file.fileId}.wav');
    final modified = DateTime(2026, 1, 1, 12);
    File(path)
      ..writeAsBytesSync(List<int>.filled(valid.length, 0))
      ..setLastModifiedSync(modified);
    final c = _SingleDeleteController(file.fileId)
      ..connected = true
      ..files = [file]
      ..localPathsByFileId[file.fileId] = path;
    addTearDown(c.dispose);

    // Warm the disk-fact cache with the unreadable header.
    expect(c.hasLocalExportCopy(file.fileId), isFalse);

    // Repair in place: same length and mtime, only the header changed. The
    // confirmation must force a re-read instead of reusing the cached facts.
    File(path)
      ..writeAsBytesSync(valid)
      ..setLastModifiedSync(modified);

    await pumpFiles(tester, c);
    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('本地已保存副本'), findsOneWidget);
    expect(find.textContaining('尚未保存到本地'), findsNothing);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.calls, isEmpty);
  });

  testWidgets('batch device delete counts exact and incomplete local copies '
      'separately', (tester) async {
    final exact = OfflineFileEntry(fileId: 1700000130, sizeBytes: 20);
    final truncated = OfflineFileEntry(fileId: 1700000131, sizeBytes: 20);
    final dir = _tempDir('device_delete_batch_exact_');
    final exactPath = File(p.join(dir.path, '${exact.fileId}.opus'))
      ..writeAsBytesSync(List<int>.filled(exact.payloadBytes, 0xAA));
    final truncatedPath = File(p.join(dir.path, '${truncated.fileId}.opus'))
      ..writeAsBytesSync(List<int>.filled(truncated.payloadBytes - 1, 0xAA));
    final c = _SingleDeleteController(exact.fileId)
      ..connected = true
      ..files = [exact, truncated]
      ..selecting = true;
    c.selectedFileIds.addAll([exact.fileId, truncated.fileId]);
    c.localPathsByFileId[exact.fileId] = exactPath.path;
    c.localPathsByFileId[truncated.fileId] = truncatedPath.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c, deviceCount: 2);

    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    expect(find.text('删除设备端录音？'), findsOneWidget);
    expect(find.textContaining('其中 1 个尚未保存到本地，删除后无法恢复'), findsOneWidget);
    expect(find.textContaining('本地已保存的 1 个不受影响'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.calls, isEmpty);
  });

  testWidgets('a stale local path whose file is gone warns again', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000150, sizeBytes: 160);
    final dir = Directory.systemTemp.createTempSync('device_delete_stale_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    // The registry still points here, but the file was removed outside the app
    // (Finder, temp cleanup). The dialog must not promise a local copy.
    final c = _SingleDeleteController(file.fileId)
      ..connected = true
      ..files = [file]
      ..localPathsByFileId[file.fileId] = p.join(
        dir.path,
        '${file.fileId}.wav',
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsOneWidget);
    expect(find.textContaining('尚未保存到本地，删除后无法恢复'), findsOneWidget);
    expect(find.textContaining('本地已保存副本'), findsNothing);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.calls, isEmpty);
  });

  testWidgets('single delete keeps the row busy and in place until confirmed', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000200, sizeBytes: 160);
    final pending = Completer<DeviceDeleteOutcome>();
    final c = _SingleDeleteController(file.fileId, pending: pending)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pump(); // pop the dialog, start the confirmed delete
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('删除这个设备端录音？'), findsNothing);
    expect(c.calls, [file.fileId]);
    expect(deviceRow(file.fileId), findsOneWidget);
    expect(find.byTooltip('正在删除'), findsOneWidget);
    expect(find.byTooltip('在设备上删除'), findsNothing);
    expect(tester.widget<IconButton>(deleteButton('正在删除')).onPressed, isNull);
    expect(
      find.descendant(
        of: deviceRow(file.fileId),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );

    pending.complete(DeviceDeleteOutcome(fileId: file.fileId, deleted: true));
    await tester.pumpAndSettle();
    expect(find.text('已删除设备端录音'), findsOneWidget);
    expect(find.byTooltip('在设备上删除'), findsOneWidget);
  });

  testWidgets('a failed confirmation keeps the row and reports it', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000300, sizeBytes: 160);
    final c =
        _SingleDeleteController(
            file.fileId,
            outcome: DeviceDeleteOutcome(
              fileId: file.fileId,
              deleted: false,
              failure: DeviceDeleteFailure.notConfirmed,
            ),
          )
          ..connected = true
          ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(c.calls, [file.fileId]);
    expect(find.text('删除未确认，设备端录音仍保留，请稍后重试'), findsOneWidget);
    expect(deviceRow(file.fileId), findsOneWidget);
  });

  testWidgets(
    'other rows, Wi-Fi download and the toolbar stay disabled while deleting',
    (tester) async {
      final deleting = OfflineFileEntry(fileId: 1700000400, sizeBytes: 160);
      final other = OfflineFileEntry(fileId: 1700000401, sizeBytes: 160);
      final pending = Completer<DeviceDeleteOutcome>();
      final c = _SingleDeleteController(deleting.fileId, pending: pending)
        ..connected = true
        ..files = [deleting, other];
      addTearDown(c.dispose);
      await pumpFiles(tester, c, deviceCount: 2);

      await tester.tap(
        find.descendant(
          of: deviceRow(deleting.fileId),
          matching: deleteButton('在设备上删除'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(c.calls, [deleting.fileId]);
      expect(
        find.descendant(
          of: deviceRow(deleting.fileId),
          matching: deleteButton('正在删除'),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<IconButton>(
              find.descendant(
                of: deviceRow(other.fileId),
                matching: deleteButton('在设备上删除'),
              ),
            )
            .onPressed,
        isNull,
        reason: 'another row must not start a second BLE delete',
      );
      final wifi = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
      expect(wifi, findsOneWidget);
      expect(tester.widget<OutlinedButton>(wifi).onPressed, isNull);

      c.selecting = true;
      c.selectedFileIds.add(other.fileId);
      c.notifyListeners();
      await tester.pump();

      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsOneWidget,
      );
      for (final tooltip in const ['删除所选', '下载所选', '取消选择']) {
        expect(
          tester.widget<IconButton>(deleteButton(tooltip)).onPressed,
          isNull,
          reason: '$tooltip must stay disabled',
        );
      }
      for (final label in const ['全选', '清空']) {
        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, label))
              .onPressed,
          isNull,
          reason: '$label must stay disabled',
        );
      }

      pending.complete(
        DeviceDeleteOutcome(fileId: deleting.fileId, deleted: true),
      );
      await tester.pumpAndSettle();
      expect(find.text('已删除设备端录音'), findsOneWidget);
    },
  );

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

  Future<void> tabTo(WidgetTester tester, Finder target, {int max = 40}) async {
    for (var i = 0; i < max; i++) {
      if (focusWithin(target)) return;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
  }

  testWidgets('keyboard Tab and Space complete a confirmed device delete', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000500, sizeBytes: 160);
    final c = _SingleDeleteController(file.fileId)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final rowDelete = find.descendant(
      of: deviceRow(file.fileId),
      matching: deleteButton('在设备上删除'),
    );
    // The tab bar/search/sort stops come first; the helper is bounded so an
    // unreachable action fails instead of hanging.
    await tabTo(tester, rowDelete);
    expect(focusWithin(rowDelete), isTrue, reason: 'Tab 必须能到达「在设备上删除」');

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsOneWidget);
    expect(c.calls, isEmpty, reason: '打开确认框不能删除');

    final confirm = find.widgetWithText(TextButton, '删除');
    await tabTo(tester, confirm, max: 4);
    expect(focusWithin(confirm), isTrue, reason: 'Tab 必须能到达确认框的「删除」');

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();

    expect(c.calls, [file.fileId]);
    expect(find.text('删除这个设备端录音？'), findsNothing);
  });

  testWidgets('Escape cancels a keyboard-opened device delete', (tester) async {
    final file = OfflineFileEntry(fileId: 1700000600, sizeBytes: 160);
    final c = _SingleDeleteController(file.fileId)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final rowDelete = find.descendant(
      of: deviceRow(file.fileId),
      matching: deleteButton('在设备上删除'),
    );
    await tabTo(tester, rowDelete);
    expect(focusWithin(rowDelete), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.text('删除这个设备端录音？'), findsNothing);
    expect(c.calls, isEmpty, reason: 'Esc 只能取消，不能删除');
    expect(deviceRow(file.fileId), findsOneWidget);
  });
}

/// Temp directory that is removed after the current test.
Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  return dir;
}

/// A plausible RIFF/WAVE prefix too short to carry a duration.
List<int> _wavStub(int length) {
  final bytes = List<int>.filled(length, 0);
  if (length >= 12) {
    bytes[0] = 0x52; // R
    bytes[1] = 0x49; // I
    bytes[2] = 0x46; // F
    bytes[3] = 0x46; // F
    bytes[8] = 0x57; // W
    bytes[9] = 0x41; // A
    bytes[10] = 0x56; // V
    bytes[11] = 0x45; // E
  }
  return bytes;
}

/// Mirrors the controller's real lock: the id is marked deleting (and the UI
/// notified) before the ACK wait, and released afterwards. [pending] lets a
/// test observe the in-flight state; otherwise the outcome resolves at once.
class _SingleDeleteController extends RecorderController {
  _SingleDeleteController(
    int fileId, {
    DeviceDeleteOutcome? outcome,
    this.pending,
  }) : outcome = outcome ?? DeviceDeleteOutcome(fileId: fileId, deleted: true),
       super(loadPersistedState: false);

  final DeviceDeleteOutcome outcome;
  final Completer<DeviceDeleteOutcome>? pending;
  final List<int> calls = [];

  /// The dialog must reach [deleteDeviceFileConfirmed] directly; the bool
  /// wrapper would hide the ACK outcome this screen reports.
  @override
  Future<bool> deleteFile(int fileId) =>
      fail('单条设备删除必须走 deleteDeviceFileConfirmed');

  @override
  Future<DeviceDeleteOutcome> deleteDeviceFileConfirmed(int fileId) async {
    calls.add(fileId);
    deletingDeviceFileIds.add(fileId);
    notifyListeners();
    try {
      return await (pending?.future ?? Future.value(outcome));
    } finally {
      deletingDeviceFileIds.remove(fileId);
      notifyListeners();
    }
  }
}
