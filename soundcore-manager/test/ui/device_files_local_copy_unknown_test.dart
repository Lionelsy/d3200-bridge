// Device-tab local-copy rendering under a bounded per-frame verification
// budget.
//
// The device tab must stay responsive with a large library: one frame may
// verify only a bounded number of unresolved local-copy candidates
// synchronously. A row whose candidate was not resolved within that budget
// stays "unknown": it must show neither the downloaded marker nor an enabled
// download action until an asynchronous reconciliation reads the disk and
// resolves it. Rows inside the budget keep their first-frame verdict: an exact
// copy shows the marker with its download action locked, and a missing copy
// stays downloadable.
//
// The second test also pins that a three-thousand-row device tab performs no
// per-file synchronous stat once a scan has primed the index. Timings are
// printed for diagnostics and never asserted.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

/// Synthetic raw Opus payload: `frames * 160` bytes. Only the length matters
/// for the `.opus` exactness rule; the bytes stay away from the Ogg magic.
Uint8List _opusPayload(int frames) {
  const frameBytes = 160;
  if (frames <= 0) throw ArgumentError.value(frames, 'frames');
  final bytes = Uint8List(frames * frameBytes);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = (0xBC + i * 31 + (i >> 3)) & 0xFF;
  }
  if (bytes[0] == 0x4F &&
      bytes[1] == 0x67 &&
      bytes[2] == 0x67 &&
      bytes[3] == 0x53) {
    bytes[0] = 0xBC;
  }
  return bytes;
}

/// Minimal BLE stand-in: the device tab only needs the controller to be
/// "connected" without touching a platform channel, and nothing here is ever
/// allowed to emit packets or connection edges.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}

late Directory _testRoot;
late Directory _exportsDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    _testRoot = Directory.systemTemp.createTempSync(
      'anker_device_tab_local_copy_',
    );
    AppPaths.debugRootOverride = _testRoot;
    _exportsDir = Directory(
      p.join(_testRoot.path, AppPaths.appDirName, 'exports'),
    );
  });

  tearDownAll(() {
    if (identical(AppPaths.debugRootOverride, _testRoot)) {
      AppPaths.debugRootOverride = null;
    }
    try {
      if (_testRoot.existsSync()) _testRoot.deleteSync(recursive: true);
    } catch (_) {
      // Best effort: a leftover temporary directory must not fail the suite.
    }
  });

  setUp(() {
    AppL10n.apply(const Locale('zh'));
    if (_exportsDir.existsSync()) _exportsDir.deleteSync(recursive: true);
    _exportsDir.createSync(recursive: true);
  });

  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));

  Finder listScrollable() => find
      .descendant(
        of: find.byKey(const ValueKey('device-recordings-refresh')),
        matching: find.byType(Scrollable),
      )
      .first;

  Finder downloadButton(int id, AppLocalizations l10n) => find.descendant(
    of: deviceRow(id),
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is IconButton && widget.tooltip != l10n.libraryDeleteOnDevice,
    ),
  );

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller,
  ) async {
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
  }

  Future<void> openDeviceTab(
    WidgetTester tester,
    AppLocalizations l10n,
    int count,
  ) async {
    await tester.tap(find.text(l10n.libraryTabDeviceCount(count)));
    await tester.pumpAndSettle();
  }

  /// Scrolls until row [id] is built. A positive [delta] scrolls down the
  /// list (towards later rows); a negative [delta] scrolls back up. The step
  /// stays below the lazy list's built window so consecutive positions always
  /// overlap and no row is skipped between two drags.
  Future<void> scrollToRow(
    WidgetTester tester,
    int id, {
    double delta = 500,
  }) async {
    await tester.scrollUntilVisible(
      deviceRow(id),
      delta,
      scrollable: listScrollable(),
      maxScrolls: 120,
    );
    await tester.pump();
  }

  void expectExactRow(
    WidgetTester tester,
    int id,
    AppLocalizations l10n,
    String sizeLabel,
  ) {
    final row = deviceRow(id);
    expect(row, findsOneWidget, reason: 'row $id should be built');
    expect(
      find.descendant(
        of: row,
        matching: find.text(l10n.libraryDeviceMetaDownloaded(sizeLabel)),
      ),
      findsOneWidget,
      reason: 'an exact local copy shows the downloaded marker',
    );
    final button = tester.widget<IconButton>(downloadButton(id, l10n));
    expect(button.tooltip, l10n.libraryDownloaded);
    expect(button.onPressed, isNull, reason: 'an exact copy locks its download');
  }

  void expectDownloadableRow(
    WidgetTester tester,
    int id,
    AppLocalizations l10n,
    String sizeLabel,
  ) {
    final row = deviceRow(id);
    expect(row, findsOneWidget, reason: 'row $id should be built');
    expect(
      find.descendant(
        of: row,
        matching: find.text(l10n.libraryDeviceMetaDownloaded(sizeLabel)),
      ),
      findsNothing,
      reason: 'a row without a local copy must not show the downloaded marker',
    );
    final button = tester.widget<IconButton>(downloadButton(id, l10n));
    expect(button.tooltip, l10n.libraryDownloadOverBluetooth);
    expect(
      button.onPressed,
      isNotNull,
      reason: 'a missing copy stays downloadable',
    );
  }

  void expectUnknownRow(
    WidgetTester tester,
    int id,
    AppLocalizations l10n,
    String sizeLabel,
  ) {
    final row = deviceRow(id);
    expect(row, findsOneWidget, reason: 'row $id should be built');
    expect(
      find.descendant(
        of: row,
        matching: find.text(l10n.libraryDeviceMetaDownloaded(sizeLabel)),
      ),
      findsNothing,
      reason: 'an unresolved row must not promise a local copy',
    );
    final button = tester.widget<IconButton>(downloadButton(id, l10n));
    expect(
      button.onPressed,
      isNull,
      reason: 'an unresolved row must not offer a download action yet',
    );
  }

  // RED — on the current code every row is resolved synchronously during the
  // frame, so the 44 rows past the 256-candidate budget already claim to be
  // saved; once the frame is bounded they stay undecided (no marker, download
  // disabled) until a reconciliation resolves them.
  testWidgets(
    'unknown device rows show neither marker nor download actions until '
    'reconciliation',
    (tester) async {
      final l10n = lookupAppLocalizations(const Locale('zh'));
      const baseId = 1783900000;
      const rowCount = 300;
      const candidateBudget = 256;
      final entries = <OfflineFileEntry>[];
      final paths = <String>[];
      for (var i = 0; i < rowCount; i++) {
        // Descending ids keep the files list order identical to the
        // newest-first display order, so row i is entries[i].
        final id = baseId - i;
        entries.add(OfflineFileEntry(fileId: id, sizeBytes: 160));
        paths.add(p.join(_exportsDir.path, '$id.opus'));
      }
      // The first candidate (row 0) and the 44 candidates past the budget
      // (rows 256..299) have byte-exact copies; rows 1..255 map to paths that
      // do not exist. One 160-unit row is eight 160 B frames (1280 bytes).
      final exactPayload = _opusPayload(8);
      for (var i = 0; i < rowCount; i++) {
        if (i == 0 || i >= candidateBudget) {
          File(paths[i]).writeAsBytesSync(exactPayload);
        }
      }
      final ble = _FakeBle();
      final c = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..files = entries;
      for (var i = 0; i < rowCount; i++) {
        c.localPathsByFileId[entries[i].fileId] = paths[i];
      }
      addTearDown(c.dispose);
      addTearDown(ble.dispose);
      final sizeLabel = entries.first.sizeLabel;

      await pumpFiles(tester, c);
      final buildSw = Stopwatch()..start();
      await openDeviceTab(tester, l10n, rowCount);
      buildSw.stop();
      // ignore: avoid_print
      print(
        'timing device_tab_build_300: build_us=${buildSw.elapsedMicroseconds}',
      );

      // First frame, inside the budget: row 0 is an exact copy (marker and
      // locked download); row 1 is missing and stays downloadable.
      expectExactRow(tester, entries[0].fileId, l10n, sizeLabel);
      expectDownloadableRow(tester, entries[1].fileId, l10n, sizeLabel);

      // The 256th candidate is still decided: row 255 stays downloadable.
      await scrollToRow(tester, entries[candidateBudget - 1].fileId);
      expectDownloadableRow(
        tester,
        entries[candidateBudget - 1].fileId,
        l10n,
        sizeLabel,
      );

      // Row 256 is the first candidate past the budget. Its file is exact on
      // disk, but the frame must not resolve it: no marker, download disabled.
      await scrollToRow(tester, entries[candidateBudget].fileId);
      expectUnknownRow(
        tester,
        entries[candidateBudget].fileId,
        l10n,
        sizeLabel,
      );

      // The last row is past the budget as well and must not claim to be saved.
      await scrollToRow(tester, entries[rowCount - 1].fileId);
      expectUnknownRow(tester, entries[rowCount - 1].fileId, l10n, sizeLabel);

      // A reconciliation pass reads the disk off the frame path and resolves
      // the 44 undecided rows; the next frame shows their real state.
      await tester.runAsync(() async {
        await c.reconcileLocalFileFactsForTesting();
      });
      await tester.pump();

      expectExactRow(tester, entries[rowCount - 1].fileId, l10n, sizeLabel);

      await scrollToRow(tester, entries[candidateBudget].fileId, delta: -500);
      expectExactRow(
        tester,
        entries[candidateBudget].fileId,
        l10n,
        sizeLabel,
      );

      // Rows whose files do not exist stay downloadable after reconciliation.
      await scrollToRow(
        tester,
        entries[candidateBudget - 1].fileId,
        delta: -500,
      );
      expectDownloadableRow(
        tester,
        entries[candidateBudget - 1].fileId,
        l10n,
        sizeLabel,
      );
    },
  );

  // RED — the current build resolves every row with a synchronous stat, so a
  // three-thousand-row device tab costs thousands of file stats per build;
  // after a scan has primed the index the build must answer from memory.
  testWidgets(
    'a three-thousand-row device tab build performs no per-file synchronous '
    'stat',
    (tester) async {
      final l10n = lookupAppLocalizations(const Locale('zh'));
      const baseId = 1800000000;
      const rowCount = 3000;
      // One 20 ms list unit = one 160 B payload frame; the exact copy of every
      // row is a single 160 B `.opus` file.
      final payload = _opusPayload(1);
      final entries = <OfflineFileEntry>[];
      final writeSw = Stopwatch()..start();
      for (var i = 0; i < rowCount; i++) {
        final id = baseId - i;
        entries.add(OfflineFileEntry(fileId: id, sizeBytes: 20));
        File(p.join(_exportsDir.path, '$id.opus')).writeAsBytesSync(payload);
      }
      writeSw.stop();
      final ble = _FakeBle();
      final c = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..files = entries;
      for (final entry in entries) {
        c.localPathsByFileId[entry.fileId] = p.join(
          _exportsDir.path,
          '${entry.fileId}.opus',
        );
      }
      addTearDown(c.dispose);
      addTearDown(ble.dispose);

      final reconcileSw = Stopwatch()..start();
      await tester.runAsync(() async {
        await c.reconcileLocalFileFactsForTesting();
      });
      reconcileSw.stop();

      await pumpFiles(tester, c);
      final filesBefore = c.localFileStatCountForTesting;
      final dirsBefore = c.localDirStatCountForTesting;
      final buildSw = Stopwatch()..start();
      await openDeviceTab(tester, l10n, rowCount);
      buildSw.stop();
      final fileStats = c.localFileStatCountForTesting - filesBefore;
      final dirStats = c.localDirStatCountForTesting - dirsBefore;
      // ignore: avoid_print
      print(
        'timing device_tab_build_3000: write_ms=${writeSw.elapsedMilliseconds} '
        'reconcile_ms=${reconcileSw.elapsedMilliseconds} '
        'build_us=${buildSw.elapsedMicroseconds} '
        'file_stats=$fileStats dir_stats=$dirStats',
      );

      expect(
        fileStats,
        0,
        reason:
            'a primed index must answer the build from memory without '
            'per-file synchronous stats',
      );

      // The zero-stat build still renders decided rows: the newest rows are
      // exact copies, so they show the marker and their download is locked.
      final top = entries.first;
      final topRow = deviceRow(top.fileId);
      expect(topRow, findsOneWidget);
      expect(
        find.descendant(
          of: topRow,
          matching: find.text(l10n.libraryDeviceMetaDownloaded(top.sizeLabel)),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<IconButton>(downloadButton(top.fileId, l10n)).onPressed,
        isNull,
      );
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is IconButton &&
              widget.tooltip == l10n.libraryDownloadOverBluetooth,
        ),
        findsNothing,
        reason: 'every rendered row is an exact copy',
      );
    },
  );

  // LOCK — a small hand-assigned library is fully decided on the first frame
  // within the verification budget: exact copies show the marker and lock
  // their download, while truncated, missing and unmapped rows stay
  // downloadable; this already holds and must keep holding.
  testWidgets(
    'first-frame decisions keep exact rows locked and missing rows '
    'downloadable',
    (tester) async {
      final l10n = lookupAppLocalizations(const Locale('zh'));
      const baseId = 1783910000;
      final entries = <OfflineFileEntry>[];
      final paths = <String>[];
      for (var i = 0; i < 5; i++) {
        final id = baseId - i;
        entries.add(OfflineFileEntry(fileId: id, sizeBytes: 160));
        paths.add(p.join(_exportsDir.path, '$id.opus'));
      }
      // Row 0 and row 3 are exact copies; row 1 is a truncated copy; row 2
      // does not exist; row 4 has no catalogue mapping at all.
      for (final i in const [0, 3]) {
        File(paths[i]).writeAsBytesSync(_opusPayload(8));
      }
      File(paths[1]).writeAsBytesSync(_opusPayload(8).sublist(0, 80));
      final ble = _FakeBle();
      final c = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..files = entries;
      for (var i = 0; i < 4; i++) {
        c.localPathsByFileId[entries[i].fileId] = paths[i];
      }
      addTearDown(c.dispose);
      addTearDown(ble.dispose);
      final sizeLabel = entries.first.sizeLabel;

      await pumpFiles(tester, c);
      await openDeviceTab(tester, l10n, entries.length);

      expectExactRow(tester, entries[0].fileId, l10n, sizeLabel);
      expectDownloadableRow(tester, entries[1].fileId, l10n, sizeLabel);
      expectDownloadableRow(tester, entries[2].fileId, l10n, sizeLabel);
      expectExactRow(tester, entries[3].fileId, l10n, sizeLabel);
      expectDownloadableRow(tester, entries[4].fileId, l10n, sizeLabel);
    },
  );
}
