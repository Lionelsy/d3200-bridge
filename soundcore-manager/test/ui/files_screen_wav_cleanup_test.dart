// Storage-strip entry point and cleanup sheet.
//
// The controller is faked here on purpose: the real filesystem contract lives
// in `wav_cleanup_controller_test.dart`. These widget tests pin the UI wiring —
// the always-visible WAV button, the read-only dry-run sheet, the second
// confirmation, cancellation, blocked/empty states and narrow layouts.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

const int _fileId = 1783917051;

WavCleanupCandidate _candidate({
  int fileId = _fileId,
  String label = '周会',
  int wavBytes = 3884,
}) {
  return WavCleanupCandidate(
    fileId: fileId,
    wavPath: '/tmp/$fileId.wav',
    opusPath: '/tmp/$fileId.opus',
    label: label,
    proof: WavCleanupProof(
      fingerprint: WavCleanupOpusFingerprint(
        bytes: 320,
        head: Uint8List(64),
        tail: Uint8List(64),
      ),
      wavBytes: wavBytes,
      opusModified: DateTime(2026, 1, 1),
      wavModified: DateTime(2026, 1, 1, 0, 0, 1),
    ),
  );
}

WavCleanupPlan _plan({
  int wavCount = 2,
  int wavBytes = 5848,
  int opusCount = 0,
  int opusBytes = 0,
  int incompleteCount = 0,
  int incompleteBytes = 0,
  int partialWavCount = 0,
  int partialWavBytes = 0,
  int rawOpusCount = 0,
  int rawOpusBytes = 0,
  int stalePartialCount = 0,
  int stalePartialBytes = 0,
  List<WavCleanupCandidate> candidates = const [],
  List<WavCleanupSkip> skips = const [],
  String? blockedReason,
}) => WavCleanupPlan(
  wavCount: wavCount,
  wavBytes: wavBytes,
  opusCount: opusCount,
  opusBytes: opusBytes,
  incompleteCount: incompleteCount,
  incompleteBytes: incompleteBytes,
  partialWavCount: partialWavCount,
  partialWavBytes: partialWavBytes,
  rawOpusCount: rawOpusCount,
  rawOpusBytes: rawOpusBytes,
  stalePartialCount: stalePartialCount,
  stalePartialBytes: stalePartialBytes,
  candidates: candidates,
  skips: skips,
  blockedReason: blockedReason,
);

class _FakeCleanupController extends RecorderController {
  _FakeCleanupController({
    required this.plan,
    required this.wavBreakdown,
    this.outcome = const WavCleanupOutcome(),
    this.partialOutcome = const WavCleanupOutcome(),
  }) : super(loadPersistedState: false, ble: _SilentBle());

  WavCleanupPlan plan;
  final WavStorageBreakdown wavBreakdown;
  WavCleanupOutcome outcome;
  WavCleanupOutcome partialOutcome;

  /// Replaces [plan] as the partial cleanup finishes, emulating the refreshed
  /// inventory (e.g. every stale `.part` is gone).
  WavCleanupPlan? afterPartialPlan;

  /// Replaces [plan] as a kept-open WAV cleanup finishes, emulating the
  /// post-run rescan (deleted rows gone, remaining rows still candidates).
  WavCleanupPlan? afterExecutePlan;

  /// When set, [executeWavCleanup] waits for it so a test can inspect the
  /// in-flight UI before the batch completes.
  Completer<void>? executeGate;

  /// When set, [prepareWavCleanup] waits for it so a test can inspect the
  /// loading state before the inventory arrives.
  Completer<WavCleanupPlan>? prepareGate;

  /// Next N [prepareWavCleanup] calls throw, emulating a directory that is
  /// temporarily unreadable while the sheet rescans after a kept-open run.
  int prepareFailuresRemaining = 0;

  int prepareCalls = 0;
  int executeCalls = 0;
  int partialCalls = 0;
  WavCleanupPlan? executedPlan;
  Set<int>? executedSelection;

  @override
  Future<WavCleanupPlan> prepareWavCleanup() async {
    prepareCalls++;
    if (prepareFailuresRemaining > 0) {
      prepareFailuresRemaining--;
      throw StateError('scan failed');
    }
    final gate = prepareGate;
    if (gate != null) return gate.future;
    return plan;
  }

  @override
  Future<WavCleanupOutcome> executeWavCleanup(
    WavCleanupPlan plan, {
    Set<int>? selectedWavFileIds,
  }) async {
    executeCalls++;
    executedPlan = plan;
    executedSelection = selectedWavFileIds == null
        ? null
        : Set<int>.of(selectedWavFileIds);
    final gate = executeGate;
    if (gate != null) await gate.future;
    final refreshed = afterExecutePlan;
    if (refreshed != null) this.plan = refreshed;
    return outcome;
  }

  @override
  Future<WavCleanupOutcome> executePartialCleanup() async {
    partialCalls++;
    final refreshed = afterPartialPlan;
    if (refreshed != null) plan = refreshed;
    return partialOutcome;
  }

  @override
  StorageSummary get storageSummary {
    final base = super.storageSummary;
    return StorageSummary(
      deviceUsedKb: base.deviceUsedKb,
      deviceTotalKb: base.deviceTotalKb,
      localCount: base.localCount,
      localBytes: base.localBytes,
      pendingDeletes: base.pendingDeletes,
      autoDeleteEnabled: base.autoDeleteEnabled,
      wav: wavBreakdown,
    );
  }
}

class _SilentBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;
}

Future<void> _pumpFiles(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(390, 844),
  double scale = 1,
  ThemeData? theme,
  bool disableAnimations = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  controller.exportedPaths = ['/tmp/$_fileId.wav'];
  controller.localPathsByFileId[_fileId] = '/tmp/$_fileId.wav';
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: controller,
      child: MaterialApp(
        theme: theme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        home: const Scaffold(body: FilesBody()),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openSheet(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('wav-storage-details')));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);
}

_FakeCleanupController _controller(
  WavCleanupPlan plan, {
  WavStorageBreakdown? breakdown,
  WavCleanupOutcome outcome = const WavCleanupOutcome(),
  WavCleanupOutcome partialOutcome = const WavCleanupOutcome(),
}) {
  final controller = _FakeCleanupController(
    plan: plan,
    wavBreakdown:
        breakdown ??
        const WavStorageBreakdown(
          count: 2,
          bytes: 5848,
          reclaimableCount: 1,
          reclaimableBytes: 3884,
        ),
    outcome: outcome,
    partialOutcome: partialOutcome,
  );
  addTearDown(controller.dispose);
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the storage strip always shows WAV count and reclaimable size', (
    tester,
  ) async {
    final controller = _controller(_plan(candidates: [_candidate()]));
    await _pumpFiles(tester, controller);

    final button = find.byKey(const ValueKey('wav-storage-details'));
    expect(button, findsOneWidget);
    expect(
      find.descendant(of: button, matching: find.text('WAV 2 · 可清理约 3.8 KB')),
      findsOneWidget,
    );
  });

  testWidgets('the sheet dry-runs and lists proven candidates', (tester) async {
    final controller = _controller(_plan(candidates: [_candidate()]));
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(controller.prepareCalls, 1);
    expect(find.text('清理 WAV 副本'), findsOneWidget);
    expect(find.byKey(const ValueKey('wav-cleanup-summary')), findsOneWidget);
    expect(find.text('可清理 1 个 · 约 3.8 KB'), findsOneWidget);
    expect(find.text('本地 WAV 2 个 · 5.7 KB'), findsOneWidget);
    expect(find.text('周会'), findsOneWidget);
    expect(controller.executeCalls, 0);
  });

  testWidgets('the sheet always repeats the single-copy warning', (
    tester,
  ) async {
    final controller = _controller(_plan(candidates: [_candidate()]));
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(
      find.byKey(const ValueKey('wav-cleanup-device-warning')),
      findsOneWidget,
    );
    expect(find.text('设备副本可能已被自动删除，本机 Opus 可能是唯一副本。'), findsOneWidget);

    // The safety note is a warning-filled bar, not the smallest grey line:
    // 12 pt / 16 pt line height, 8 × 4 padding, 6 pt radius.
    final warning = find.byKey(const ValueKey('wav-cleanup-device-warning'));
    final box = tester.widget<Container>(warning);
    final decoration = box.decoration! as BoxDecoration;
    expect(decoration.color, AppColors.warningFill);
    expect(decoration.borderRadius, AppRadius.controlBorder);
    expect(box.padding, const EdgeInsets.symmetric(horizontal: 8, vertical: 4));
    final warningText = tester.widget<Text>(
      find.descendant(of: warning, matching: find.byType(Text)),
    );
    expect(
      warningText.style,
      AppType.secondary.copyWith(color: AppColors.warning),
    );
    expect(tester.getTopLeft(warning).dx, AppSpacing.lg);
    expect(
      tester.getTopRight(warning).dx,
      tester.getTopRight(find.byKey(const ValueKey('wav-cleanup-sheet'))).dx -
          AppSpacing.lg,
    );
  });

  testWidgets(
    'the candidate list uses comfortable rows and 8 pt section spacing',
    (tester) async {
      final controller = _controller(
        _plan(
          wavCount: 3,
          wavBytes: 6000,
          candidates: [
            _candidate(fileId: _fileId + 1, label: '会议 1', wavBytes: 1000),
            _candidate(fileId: _fileId + 2, label: '会议 2', wavBytes: 2000),
            _candidate(fileId: _fileId + 3, label: '会议 3', wavBytes: 3000),
          ],
        ),
      );
      await _pumpFiles(tester, controller, size: const Size(390, 1400));
      await _openSheet(tester);

      final rows = find.byType(CheckboxListTile);
      expect(rows, findsNWidgets(3));
      for (final tile in tester.widgetList<CheckboxListTile>(rows)) {
        expect(tile.dense, isNot(isTrue), reason: 'dense rows shrink tap targets');
      }
      for (final row in rows.evaluate()) {
        expect(
          tester.getSize(find.byWidget(row.widget)).height,
          greaterThanOrEqualTo(56),
          reason: 'candidate rows keep a comfortable tap target',
        );
      }

      final summary = find.byKey(const ValueKey('wav-cleanup-summary'));
      final note = find.byKey(const ValueKey('wav-cleanup-scan-note'));
      expect(
        tester.getTopLeft(note).dy - tester.getBottomLeft(summary).dy,
        closeTo(AppSpacing.sm, 0.5),
        reason: 'summary and scan note are separated by 8 pt',
      );

      final bulk = find.byKey(const ValueKey('wav-cleanup-bulk-actions'));
      final label = find.text('勾选要清理的 WAV（默认不选）：');
      expect(
        tester.getTopLeft(bulk).dy - tester.getBottomLeft(label).dy,
        closeTo(AppSpacing.sm, 0.5),
        reason: 'candidate label to bulk actions is 8 pt',
      );
      expect(
        tester.getTopLeft(rows.first).dy - tester.getBottomLeft(bulk).dy,
        closeTo(AppSpacing.sm, 0.5),
        reason: 'bulk actions to first candidate is 8 pt',
      );
      final firstRect = tester.getRect(rows.at(0));
      final secondRect = tester.getRect(rows.at(1));
      final thirdRect = tester.getRect(rows.at(2));
      expect(
        secondRect.top - firstRect.bottom,
        closeTo(AppSpacing.sm, 0.5),
        reason: 'candidate rows are separated by 8 pt',
      );
      expect(
        thirdRect.top - secondRect.bottom,
        closeTo(AppSpacing.sm, 0.5),
        reason: 'candidate rows are separated by 8 pt',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancel closes the sheet without deleting anything', (
    tester,
  ) async {
    final controller = _controller(_plan(candidates: [_candidate()]));
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    await tester.tap(find.byKey(const ValueKey('wav-cleanup-cancel')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
    expect(controller.executeCalls, 0);
    expect(controller.executedPlan, isNull);
  });

  testWidgets(
    'deletion requires the second confirmation and reports the result',
    (tester) async {
      final plan = _plan(candidates: [_candidate()]);
      final controller = _controller(
        plan,
        outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 3884),
      );
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      // Nothing is preselected: the confirm button stays disabled until the
      // user ticks a row.
      final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
      expect(
        tester.widget<FilledButton>(confirm).onPressed,
        isNull,
        reason: 'the sheet must never preselect a WAV',
      );
      final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('删除这些 WAV？'), findsOneWidget);
      expect(find.textContaining('将永久删除选中的 1 个 WAV'), findsOneWidget);
      expect(find.textContaining('保留对应的 Opus'), findsOneWidget);
      // The dialog repeats the single-copy warning shown above the list.
      expect(
        find.textContaining('设备副本可能已被自动删除，本机 Opus 可能是唯一副本。'),
        findsNWidgets(2),
      );

      // Cancelling the dialog must not execute the plan; the sheet stays open.
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('取消'),
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.executeCalls, 0);
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);

      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清理'),
        ),
      );
      await tester.pumpAndSettle();

      expect(controller.executeCalls, 1);
      expect(controller.executedPlan, same(plan));
      expect(controller.executedSelection, {_fileId});
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
      expect(find.text('已清理 1 个 WAV，释放 3.8 KB'), findsOneWidget);
    },
  );

  testWidgets('a blocked state shows the reason and disables cleanup', (
    tester,
  ) async {
    final controller = _controller(
      _plan(
        wavCount: 1,
        wavBytes: 1964,
        blockedReason: '录音正在使用，请结束后再清理',
        skips: [
          const WavCleanupSkip(
            fileId: _fileId,
            path: '/tmp/$_fileId.wav',
            reason: WavCleanupSkipReason.blocked,
          ),
        ],
      ),
      breakdown: const WavStorageBreakdown(
        count: 1,
        bytes: 1964,
        reclaimableCount: 0,
        reclaimableBytes: 0,
      ),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(find.byKey(const ValueKey('wav-cleanup-blocked')), findsOneWidget);
    expect(find.text('录音正在使用，请结束后再清理'), findsOneWidget);
    expect(find.byKey(const ValueKey('wav-cleanup-summary')), findsNothing);
    // The inventory is read-only information and stays visible even while the
    // action itself is refused.
    expect(find.byKey(const ValueKey('wav-cleanup-stats')), findsOneWidget);
    expect(find.text('本地 WAV 1 个 · 1.9 KB'), findsOneWidget);
    final confirm = tester.widget<FilledButton>(
      find.byKey(const ValueKey('wav-cleanup-confirm')),
    );
    expect(confirm.onPressed, isNull);
  });

  testWidgets('zero candidates never enables the cleanup button', (
    tester,
  ) async {
    final controller = _controller(
      _plan(
        wavCount: 1,
        wavBytes: 1964,
        skips: [
          const WavCleanupSkip(
            fileId: _fileId,
            path: '/tmp/$_fileId.wav',
            reason: WavCleanupSkipReason.missingOpus,
          ),
        ],
      ),
      breakdown: const WavStorageBreakdown(
        count: 1,
        bytes: 1964,
        reclaimableCount: 0,
        reclaimableBytes: 0,
      ),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(find.text('可清理 0 个 · 约 0 B'), findsOneWidget);
    expect(find.textContaining('1 个 WAV 暂不清理'), findsOneWidget);
    final confirm = tester.widget<FilledButton>(
      find.byKey(const ValueKey('wav-cleanup-confirm')),
    );
    expect(confirm.onPressed, isNull);
  });

  testWidgets('the sheet fits a 360 px window at 1.3x text without overflow', (
    tester,
  ) async {
    final controller = _controller(
      _plan(
        candidates: [_candidate()],
        stalePartialCount: 1,
        stalePartialBytes: 100,
      ),
    );
    await _pumpFiles(
      tester,
      controller,
      size: const Size(360, 640),
      scale: 1.3,
    );
    await _openSheet(tester);

    expect(tester.takeException(), isNull);
    expect(find.text('清理 WAV 副本'), findsOneWidget);
    expect(find.text('可清理 1 个 · 约 3.8 KB'), findsOneWidget);
    await tester.ensureVisible(
      find.byKey(const ValueKey('wav-cleanup-partials')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  group('per-row selection', () {
    /// Seven candidates with distinct sizes, so “selected bytes” can never be
    /// confused with the batch total.
    List<WavCleanupCandidate> many() => [
      for (var i = 1; i <= 7; i++)
        _candidate(fileId: _fileId + i, label: '会议 $i', wavBytes: 1000 * i),
    ];

    WavCleanupPlan manyPlan() =>
        _plan(wavCount: 7, wavBytes: 28000, candidates: many());

    testWidgets('every candidate is listed and none is preselected', (
      tester,
    ) async {
      final controller = _controller(manyPlan());
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      // The old UI stopped after six rows; the list must be complete.
      expect(find.byType(CheckboxListTile), findsNWidgets(7));
      for (var i = 1; i <= 7; i++) {
        final row = find.byKey(
          ValueKey('wav-cleanup-candidate-${_fileId + i}'),
        );
        expect(row, findsOneWidget);
        expect(
          tester.widget<CheckboxListTile>(row).value,
          isFalse,
          reason: 'a WAV is never preselected for deletion',
        );
      }
      expect(find.text('勾选要清理的 WAV（默认不选）：'), findsOneWidget);
      expect(find.text('可清理 7 个 · 约 27.3 KB'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('wav-cleanup-confirm')),
            )
            .onPressed,
        isNull,
      );
    });

    testWidgets('selecting one row deletes only that id', (tester) async {
      final plan = manyPlan();
      final controller = _controller(
        plan,
        outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 3000),
      );
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      final row = find.byKey(
        const ValueKey('wav-cleanup-candidate-1783917054'),
      );
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(row).value, isTrue);

      final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();

      final dialog = find.byType(AlertDialog);
      expect(find.text('删除这些 WAV？'), findsOneWidget);
      expect(find.textContaining('将永久删除选中的 1 个 WAV'), findsOneWidget);
      expect(
        find.descendant(of: dialog, matching: find.textContaining('约 2.9 KB')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.textContaining('27.3 KB')),
        findsNothing,
        reason: 'the dialog must report the selection, not the whole plan',
      );

      await tester.tap(find.descendant(of: dialog, matching: find.text('清理')));
      await tester.pumpAndSettle();

      expect(controller.executeCalls, 1);
      expect(controller.executedPlan, same(plan));
      expect(controller.executedSelection, {1783917054});
      expect(find.text('已清理 1 个 WAV，释放 2.9 KB'), findsOneWidget);
    });

    testWidgets('seven rows scroll at 360 px / 1.3x without overflow', (
      tester,
    ) async {
      final controller = _controller(manyPlan());
      await _pumpFiles(
        tester,
        controller,
        size: const Size(360, 640),
        scale: 1.3,
      );
      await _openSheet(tester);

      expect(tester.takeException(), isNull);
      final lastRow = find.byKey(
        ValueKey('wav-cleanup-candidate-${_fileId + 7}'),
      );
      await tester.ensureVisible(lastRow);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(lastRow, findsOneWidget);
    });
  });

  // ── Bulk selection and kept-open results ────────────────────────────
  group('cleanup-sheet bulk selection', () {
    final ids = [_fileId + 1, _fileId + 2, _fileId + 3];

    List<WavCleanupCandidate> candidates() => [
      _candidate(fileId: ids[0], label: '会议 1', wavBytes: 1000),
      _candidate(fileId: ids[1], label: '会议 2', wavBytes: 2000),
      _candidate(fileId: ids[2], label: '会议 3', wavBytes: 3000),
    ];

    Finder selectAll() => find.byKey(const ValueKey('wav-cleanup-select-all'));
    Finder clearSelection() =>
        find.byKey(const ValueKey('wav-cleanup-clear-selection'));
    Finder confirm() => find.byKey(const ValueKey('wav-cleanup-confirm'));

    testWidgets(
      'select-all covers only proven candidates, reports their total and '
      'executes exactly those ids',
      (tester) async {
        final skippedId = _fileId + 9;
        final plan = _plan(
          wavCount: 4,
          wavBytes: 9000,
          candidates: candidates(),
          skips: [
            WavCleanupSkip(
              fileId: skippedId,
              path: '/tmp/$skippedId.wav',
              reason: WavCleanupSkipReason.missingOpus,
            ),
          ],
        );
        final controller = _controller(
          plan,
          outcome: const WavCleanupOutcome(deleted: 3, freedBytes: 6000),
        );
        await _pumpFiles(tester, controller);
        await _openSheet(tester);

        // The sheet starts empty and the action is disabled: a WAV is never
        // preselected, even with several candidates.
        expect(
          tester.widget<FilledButton>(confirm()).onPressed,
          isNull,
          reason: 'a WAV is never preselected for deletion',
        );
        expect(find.text('已选 0 个 · 约 0 B'), findsOneWidget);

        await tester.ensureVisible(selectAll());
        await tester.pumpAndSettle();
        await tester.tap(selectAll());
        await tester.pumpAndSettle();

        expect(find.text('已选 3 个 · 约 5.9 KB'), findsOneWidget);
        for (final candidate in candidates()) {
          expect(
            tester
                .widget<CheckboxListTile>(
                  find.byKey(
                    ValueKey('wav-cleanup-candidate-${candidate.fileId}'),
                  ),
                )
                .value,
            isTrue,
          );
        }
        expect(
          find.byKey(ValueKey('wav-cleanup-candidate-$skippedId')),
          findsNothing,
          reason: 'a skipped WAV has no row and cannot be selected',
        );
        expect(
          controller.executeCalls,
          0,
          reason: 'select-all is only a selection until the confirmation',
        );

        // "清空" returns to the same empty, disabled state.
        await tester.ensureVisible(clearSelection());
        await tester.pumpAndSettle();
        await tester.tap(clearSelection());
        await tester.pumpAndSettle();
        expect(find.text('已选 0 个 · 约 0 B'), findsOneWidget);
        expect(tester.widget<FilledButton>(confirm()).onPressed, isNull);

        await tester.ensureVisible(selectAll());
        await tester.pumpAndSettle();
        await tester.tap(selectAll());
        await tester.pumpAndSettle();
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();

        final dialog = find.byType(AlertDialog);
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining('将永久删除选中的 3 个 WAV'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining('约 5.9 KB'),
          ),
          findsOneWidget,
        );
        await tester.tap(
          find.descendant(of: dialog, matching: find.text('清理')),
        );
        await tester.pumpAndSettle();

        expect(controller.executedSelection, ids.toSet());
        expect(
          controller.executedSelection,
          isNot(contains(skippedId)),
          reason: 'select-all must never include a skipped WAV',
        );
        expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
        expect(find.text('已清理 3 个 WAV，释放 5.9 KB'), findsOneWidget);
      },
    );

    testWidgets(
      'newest-first rows let the user keep the newest N by unticking them',
      (tester) async {
        final oldest = _candidate(fileId: ids[0], label: '较早', wavBytes: 1000);
        final middle = _candidate(fileId: ids[1], label: '中间', wavBytes: 2000);
        final newest = _candidate(fileId: ids[2], label: '最新', wavBytes: 3000);
        final plan = _plan(
          wavCount: 3,
          wavBytes: 6000,
          // Scan order is oldest-first; the sheet must not display it that way.
          candidates: [oldest, middle, newest],
        );
        final controller = _controller(
          plan,
          outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 1000),
        );
        await _pumpFiles(tester, controller);
        await _openSheet(tester);

        final order = tester
            .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
            .map((tile) => tile.key)
            .toList();
        expect(order, [
          ValueKey('wav-cleanup-candidate-${ids[2]}'),
          ValueKey('wav-cleanup-candidate-${ids[1]}'),
          ValueKey('wav-cleanup-candidate-${ids[0]}'),
        ], reason: 'the newest recording must be listed first');

        await tester.ensureVisible(selectAll());
        await tester.pumpAndSettle();
        await tester.tap(selectAll());
        await tester.pumpAndSettle();
        expect(find.text('已选 3 个 · 约 5.9 KB'), findsOneWidget);

        // "Keep the newest 2" is select-all followed by unticking those two
        // rows; no separate numeric control exists.
        for (final id in [ids[2], ids[1]]) {
          final row = find.byKey(ValueKey('wav-cleanup-candidate-$id'));
          await tester.ensureVisible(row);
          await tester.pumpAndSettle();
          await tester.tap(row);
          await tester.pumpAndSettle();
        }
        expect(find.text('已选 1 个 · 约 1000 B'), findsOneWidget);

        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining('将永久删除选中的 1 个 WAV'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining('约 1000 B'),
          ),
          findsOneWidget,
          reason: 'the confirmation must show the kept-back selection only',
        );
        await tester.tap(
          find.descendant(of: dialog, matching: find.text('清理')),
        );
        await tester.pumpAndSettle();

        expect(controller.executedSelection, {ids[0]});
        expect(find.text('已清理 1 个 WAV，释放 1000 B'), findsOneWidget);
      },
    );

    testWidgets('a running batch disables cancel and confirm', (tester) async {
      final candidate = _candidate(fileId: ids[0], wavBytes: 1000);
      final plan = _plan(wavCount: 1, wavBytes: 1000, candidates: [candidate]);
      final controller = _controller(
        plan,
        outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 1000),
      );
      final gate = Completer<void>();
      controller.executeGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      final row = find.byKey(ValueKey('wav-cleanup-candidate-${ids[0]}'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.ensureVisible(confirm());
      await tester.pumpAndSettle();
      await tester.tap(confirm());
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清理'),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('正在清理，请勿退出…'), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const ValueKey('wav-cleanup-cancel')),
            )
            .onPressed,
        isNull,
      );
      expect(tester.widget<FilledButton>(confirm()).onPressed, isNull);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
      expect(find.text('已清理 1 个 WAV，释放 1000 B'), findsOneWidget);
    });

    testWidgets('a candidate row shows its date, duration and WAV size', (
      tester,
    ) async {
      const wavBytes = 44 + 1920 * 150; // 150 frames = 3 s
      final controller = _controller(
        _plan(
          wavCount: 1,
          wavBytes: wavBytes,
          candidates: [_candidate(wavBytes: wavBytes)],
        ),
      );
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      final at = DateTime.fromMillisecondsSinceEpoch(_fileId * 1000);
      String two(int value) => value.toString().padLeft(2, '0');
      final date =
          '${at.year}-${two(at.month)}-${two(at.day)} '
          '${two(at.hour)}:${two(at.minute)}';
      expect(find.text('$date · 00:03 · 281.3 KB'), findsOneWidget);
    });

    testWidgets('a WAV-free inventory explains that nothing can be cleaned', (
      tester,
    ) async {
      final controller = _controller(
        _plan(wavCount: 0, wavBytes: 0),
        breakdown: const WavStorageBreakdown(),
      );
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      expect(find.byKey(const ValueKey('wav-cleanup-empty')), findsOneWidget);
      expect(find.text('本地没有 WAV 副本。'), findsOneWidget);
    });

    testWidgets('an all-skipped inventory explains why no row is listed', (
      tester,
    ) async {
      final controller = _controller(
        _plan(
          wavCount: 1,
          wavBytes: 1964,
          skips: [
            WavCleanupSkip(
              fileId: _fileId,
              path: '/tmp/$_fileId.wav',
              reason: WavCleanupSkipReason.missingOpus,
            ),
          ],
        ),
      );
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      expect(find.byKey(const ValueKey('wav-cleanup-empty')), findsOneWidget);
      expect(find.textContaining('没有可清理的 WAV。只有同时存在唯一 Opus'), findsOneWidget);
      expect(find.text('本地没有 WAV 副本。'), findsNothing);
    });

    testWidgets('an all-failed run stays open and shows every reason', (
      tester,
    ) async {
      final first = _candidate(fileId: ids[0], wavBytes: 1000);
      final second = _candidate(fileId: ids[1], wavBytes: 2000);
      final plan = _plan(
        wavCount: 2,
        wavBytes: 3000,
        candidates: [first, second],
      );
      final controller = _controller(
        plan,
        outcome: WavCleanupOutcome(
          failed: ['${ids[0]}.wav：文件已变化', '${ids[1]}.wav：设备端删除待确认'],
          refusedReason: '没有可清理的 WAV',
        ),
      )..afterExecutePlan = plan;
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      await tester.tap(selectAll());
      await tester.pumpAndSettle();
      await tester.ensureVisible(confirm());
      await tester.pumpAndSettle();
      await tester.tap(confirm());
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清理'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);
      expect(
        controller.prepareCalls,
        2,
        reason: 'a non-clean run rescans the inventory before staying open',
      );
      expect(find.text('没有可清理的 WAV'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('wav-cleanup-run-failed')),
        findsOneWidget,
      );
      // Every reason must stay visible; the user needs all of them to decide
      // what to retry.
      for (final (index, reason) in [
        '${ids[0]}.wav：文件已变化',
        '${ids[1]}.wav：设备端删除待确认',
      ].indexed) {
        expect(
          find.byKey(ValueKey('wav-cleanup-run-failed-$index')),
          findsOneWidget,
        );
        expect(find.text(reason), findsOneWidget);
      }
      // Failed items keep their ticks after the successful rescan.
      for (final id in [ids[0], ids[1]]) {
        expect(
          tester
              .widget<CheckboxListTile>(
                find.byKey(ValueKey('wav-cleanup-candidate-$id')),
              )
              .value,
          isTrue,
        );
      }
      expect(find.text('已选 2 个 · 约 2.9 KB'), findsOneWidget);
    });

    testWidgets(
      'a partial run rescans, shrinks the selection and shows the kept row',
      (tester) async {
        final kept = _candidate(fileId: ids[0], wavBytes: 1000);
        final deleted = _candidate(fileId: ids[1], wavBytes: 2000);
        final plan = _plan(
          wavCount: 2,
          wavBytes: 3000,
          candidates: [kept, deleted],
        );
        final controller =
            _controller(
                plan,
                outcome: WavCleanupOutcome(
                  deleted: 1,
                  freedBytes: 2000,
                  failed: ['${ids[0]}.wav：文件已变化'],
                ),
              )
              ..afterExecutePlan = _plan(
                wavCount: 1,
                wavBytes: 1000,
                candidates: [kept],
              );
        await _pumpFiles(tester, controller);
        await _openSheet(tester);

        await tester.tap(selectAll());
        await tester.pumpAndSettle();
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('清理'),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);
        expect(find.text('已清理 1 个 WAV，释放 2.0 KB；1 个已保留。'), findsOneWidget);
        expect(find.text('${ids[0]}.wav：文件已变化'), findsOneWidget);
        expect(find.text('已选 1 个 · 约 1000 B'), findsOneWidget);
        expect(
          find.byKey(ValueKey('wav-cleanup-candidate-${ids[1]}')),
          findsNothing,
          reason: 'the refreshed plan no longer contains the deleted WAV',
        );
        expect(
          tester
              .widget<CheckboxListTile>(
                find.byKey(ValueKey('wav-cleanup-candidate-${ids[0]}')),
              )
              .value,
          isTrue,
          reason: 'the kept row stays selected after the rescan',
        );
      },
    );
  });

  // ── Kept-open failure reasons, failed rescan and retry ──────────
  group('kept-open failure details and rescan retry', () {
    final ids = [_fileId + 1, _fileId + 2, _fileId + 3];

    Finder confirm() => find.byKey(const ValueKey('wav-cleanup-confirm'));
    Finder selectAll() => find.byKey(const ValueKey('wav-cleanup-select-all'));

    Future<void> tapDialogCleanup(WidgetTester tester) async {
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清理'),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'a partial run shows every failure reason and keeps failed rows ticked',
      (tester) async {
        final keptA = _candidate(fileId: ids[0], label: '会议 A', wavBytes: 1000);
        final keptB = _candidate(fileId: ids[1], label: '会议 B', wavBytes: 2000);
        final deleted = _candidate(
          fileId: ids[2],
          label: '会议 C',
          wavBytes: 3000,
        );
        final plan = _plan(
          wavCount: 3,
          wavBytes: 6000,
          candidates: [keptA, keptB, deleted],
        );
        final reasons = ['${ids[0]}.wav：文件已变化', '${ids[1]}.wav：设备端删除待确认'];
        final controller =
            _controller(
                plan,
                outcome: WavCleanupOutcome(
                  deleted: 1,
                  freedBytes: 3000,
                  failed: reasons,
                ),
              )
              ..afterExecutePlan = _plan(
                wavCount: 2,
                wavBytes: 3000,
                candidates: [keptA, keptB],
              );
        await _pumpFiles(tester, controller);
        await _openSheet(tester);

        await tester.tap(selectAll());
        await tester.pumpAndSettle();
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        await tapDialogCleanup(tester);

        expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);
        expect(find.text('已清理 1 个 WAV，释放 2.9 KB；2 个已保留。'), findsOneWidget);
        // Both reasons are visible, not only the first one.
        for (final (index, reason) in reasons.indexed) {
          expect(
            find.byKey(ValueKey('wav-cleanup-run-failed-$index')),
            findsOneWidget,
          );
          expect(find.text(reason), findsOneWidget);
        }
        // The deleted row is gone; both failed rows stay ticked so a retry
        // starts from the same selection.
        expect(
          find.byKey(ValueKey('wav-cleanup-candidate-${ids[2]}')),
          findsNothing,
        );
        for (final id in [ids[0], ids[1]]) {
          expect(
            tester
                .widget<CheckboxListTile>(
                  find.byKey(ValueKey('wav-cleanup-candidate-$id')),
                )
                .value,
            isTrue,
          );
        }
        expect(find.text('已选 2 个 · 约 2.9 KB'), findsOneWidget);
        expect(controller.executeCalls, 1);
      },
    );

    testWidgets(
      'a failed rescan keeps the outcome visible, blocks the old plan and '
      'then retries with the kept selection',
      (tester) async {
        final plan = _plan(
          wavCount: 2,
          wavBytes: 3000,
          candidates: [
            _candidate(fileId: ids[0], wavBytes: 1000),
            _candidate(fileId: ids[1], wavBytes: 2000),
          ],
        );
        final controller = _controller(
          plan,
          outcome: WavCleanupOutcome(
            failed: ['${ids[0]}.wav：文件已变化'],
            refusedReason: '没有可清理的 WAV',
          ),
        );
        await _pumpFiles(tester, controller);
        await _openSheet(tester);
        expect(controller.prepareCalls, 1);

        await tester.tap(selectAll());
        await tester.pumpAndSettle();
        expect(find.text('已选 2 个 · 约 2.9 KB'), findsOneWidget);

        // The automatic rescan after the kept-open run throws.
        controller.prepareFailuresRemaining = 1;
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        await tapDialogCleanup(tester);

        expect(controller.executeCalls, 1);
        expect(controller.prepareCalls, 2);
        // The last result is still visible even though the plan is hidden.
        expect(
          find.byKey(const ValueKey('wav-cleanup-load-error')),
          findsOneWidget,
        );
        expect(find.text('无法统计 WAV，请稍后重试'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('wav-cleanup-run-result')),
          findsOneWidget,
        );
        expect(find.text('没有可清理的 WAV'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('wav-cleanup-run-failed-0')),
          findsOneWidget,
        );
        expect(find.text('${ids[0]}.wav：文件已变化'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('wav-cleanup-rescan')),
          findsOneWidget,
        );

        // The old plan is not offered for display or execution.
        for (final id in [ids[0], ids[1]]) {
          expect(
            find.byKey(ValueKey('wav-cleanup-candidate-$id')),
            findsNothing,
          );
        }
        expect(tester.widget<FilledButton>(confirm()).onPressed, isNull);
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(
          controller.executeCalls,
          1,
          reason: 'a failed rescan must never reuse the stale plan',
        );

        // Retry: the rescan succeeds and the retained selection is still
        // ticked, so the user can clean again without re-selecting.
        controller.plan = _plan(
          wavCount: 2,
          wavBytes: 3000,
          candidates: [
            _candidate(fileId: ids[0], wavBytes: 1000),
            _candidate(fileId: ids[1], wavBytes: 2000),
          ],
        );
        controller.outcome = const WavCleanupOutcome(
          deleted: 2,
          freedBytes: 3000,
        );
        final rescan = find.byKey(const ValueKey('wav-cleanup-rescan'));
        await tester.ensureVisible(rescan);
        await tester.pumpAndSettle();
        await tester.tap(rescan);
        await tester.pumpAndSettle();

        expect(controller.prepareCalls, 3);
        expect(
          find.byKey(const ValueKey('wav-cleanup-load-error')),
          findsNothing,
        );
        for (final id in [ids[0], ids[1]]) {
          final row = find.byKey(ValueKey('wav-cleanup-candidate-$id'));
          expect(row, findsOneWidget);
          expect(tester.widget<CheckboxListTile>(row).value, isTrue);
        }
        expect(tester.widget<FilledButton>(confirm()).onPressed, isNotNull);
        // The previous outcome stays visible until the next run starts.
        expect(find.text('没有可清理的 WAV'), findsOneWidget);

        // The second cleanup still needs the confirmation dialog and goes
        // through the refreshed plan with the retained selection.
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('将永久删除选中的 2 个 WAV'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('约 2.9 KB'),
          ),
          findsOneWidget,
        );
        await tapDialogCleanup(tester);

        expect(controller.executeCalls, 2);
        expect(controller.executedPlan, same(controller.plan));
        expect(controller.executedSelection, {ids[0], ids[1]});
        // A clean full success still closes the sheet and shows the snackbar.
        expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
        expect(find.text('已清理 2 个 WAV，释放 2.9 KB'), findsOneWidget);
      },
    );

    testWidgets(
      'a real blocked auto-rescan keeps the failed ticks, blocks the stale '
      'plan and rescan-retries the retained selection',
      (tester) async {
        final keptA = _candidate(fileId: ids[0], label: '会议 A', wavBytes: 1000);
        final keptB = _candidate(fileId: ids[1], label: '会议 B', wavBytes: 2000);
        final deleted = _candidate(
          fileId: ids[2],
          label: '会议 C',
          wavBytes: 3000,
        );
        final plan = _plan(
          wavCount: 3,
          wavBytes: 6000,
          candidates: [keptA, keptB, deleted],
        );
        final reasons = ['${ids[0]}.wav：文件已变化', '${ids[1]}.wav：设备端删除待确认'];
        // A real blocked plan, as `prepareWavCleanup` returns it: no throw,
        // no candidates, every WAV refused with `blocked`.
        final blockedPlan = _plan(
          wavCount: 3,
          wavBytes: 6000,
          blockedReason: '录音正在使用，请结束后再清理',
          stalePartialCount: 2,
          stalePartialBytes: 5000,
          skips: [
            for (final id in ids)
              WavCleanupSkip(
                fileId: id,
                path: '/tmp/$id.wav',
                reason: WavCleanupSkipReason.blocked,
              ),
          ],
        );
        final controller = _controller(
          plan,
          outcome: WavCleanupOutcome(
            deleted: 1,
            freedBytes: 3000,
            failed: reasons,
          ),
        )..afterExecutePlan = blockedPlan;
        await _pumpFiles(tester, controller);
        await _openSheet(tester);

        await tester.tap(selectAll());
        await tester.pumpAndSettle();
        expect(find.text('已选 3 个 · 约 5.9 KB'), findsOneWidget);

        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        await tapDialogCleanup(tester);

        expect(controller.executeCalls, 1);
        expect(controller.executedSelection, {ids[0], ids[1], ids[2]});
        expect(controller.prepareCalls, 2);

        // The kept-open run rescanned into a blocked plan: its reason and the
        // previous run's result must both stay visible.
        expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('wav-cleanup-blocked')),
          findsOneWidget,
        );
        expect(find.text('录音正在使用，请结束后再清理'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('wav-cleanup-run-result')),
          findsOneWidget,
        );
        expect(find.text('已清理 1 个 WAV，释放 2.9 KB；2 个已保留。'), findsOneWidget);
        for (final (index, reason) in reasons.indexed) {
          expect(
            find.byKey(ValueKey('wav-cleanup-run-failed-$index')),
            findsOneWidget,
          );
          expect(find.text(reason), findsOneWidget);
        }

        // The blocked branch offers a rescan and nothing executable. Its own
        // key keeps it mutually exclusive with the load-error branch.
        final rescan = find.byKey(const ValueKey('wav-cleanup-rescan-blocked'));
        expect(rescan, findsOneWidget);
        expect(tester.widget<OutlinedButton>(rescan).onPressed, isNotNull);
        expect(tester.widget<FilledButton>(confirm()).onPressed, isNull);
        final partials = find.byKey(const ValueKey('wav-cleanup-partials'));
        expect(partials, findsOneWidget);
        expect(tester.widget<OutlinedButton>(partials).onPressed, isNull);
        for (final id in ids) {
          expect(
            find.byKey(ValueKey('wav-cleanup-candidate-$id')),
            findsNothing,
            reason: 'a blocked plan must not render candidate rows',
          );
        }

        // Tapping the disabled cleanup button must not open a dialog or reach
        // the executor with the stale selection.
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(controller.executeCalls, 1);

        // The inventory recovers: the rescan succeeds and intersects the
        // retained ticks with the fresh candidates (the deleted row is gone).
        controller
          ..afterExecutePlan = null
          ..plan = _plan(
            wavCount: 2,
            wavBytes: 3000,
            candidates: [keptA, keptB],
          )
          ..outcome = const WavCleanupOutcome(deleted: 2, freedBytes: 3000);
        await tester.ensureVisible(rescan);
        await tester.pumpAndSettle();
        await tester.tap(rescan);
        await tester.pumpAndSettle();

        expect(controller.prepareCalls, 3);
        expect(find.byKey(const ValueKey('wav-cleanup-blocked')), findsNothing);
        expect(
          find.byKey(const ValueKey('wav-cleanup-summary')),
          findsOneWidget,
        );
        for (final id in [ids[0], ids[1]]) {
          final row = find.byKey(ValueKey('wav-cleanup-candidate-$id'));
          expect(row, findsOneWidget);
          expect(tester.widget<CheckboxListTile>(row).value, isTrue);
        }
        expect(
          find.byKey(ValueKey('wav-cleanup-candidate-${ids[2]}')),
          findsNothing,
        );
        expect(find.text('已选 2 个 · 约 2.9 KB'), findsOneWidget);
        expect(tester.widget<FilledButton>(confirm()).onPressed, isNotNull);
        // The previous result stays visible until the next run starts.
        expect(find.text('已清理 1 个 WAV，释放 2.9 KB；2 个已保留。'), findsOneWidget);

        // Retrying still requires the dialog and executes exactly the kept
        // selection through the refreshed plan.
        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        expect(dialog, findsOneWidget);
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining('将永久删除选中的 2 个 WAV'),
          ),
          findsOneWidget,
        );
        await tapDialogCleanup(tester);

        expect(controller.executeCalls, 2);
        expect(controller.executedSelection, {ids[0], ids[1]});
        expect(controller.executedPlan, same(controller.plan));
        expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
        expect(find.text('已清理 2 个 WAV，释放 2.9 KB'), findsOneWidget);
      },
    );

    testWidgets(
      'a blocked plan that still carries candidates never enables execution',
      (tester) async {
        final keptA = _candidate(fileId: ids[0], wavBytes: 1000);
        final keptB = _candidate(fileId: ids[1], wavBytes: 2000);
        final plan = _plan(
          wavCount: 2,
          wavBytes: 3000,
          candidates: [keptA, keptB],
        );
        // Deliberately non-empty: the UI must trust `blockedReason` over the
        // candidate list and the retained selection.
        final blockedWithCandidates = _plan(
          wavCount: 2,
          wavBytes: 3000,
          candidates: [keptA, keptB],
          stalePartialCount: 1,
          stalePartialBytes: 100,
          blockedReason: '正在准备播放文件',
          skips: [
            for (final id in [ids[0], ids[1]])
              WavCleanupSkip(
                fileId: id,
                path: '/tmp/$id.wav',
                reason: WavCleanupSkipReason.blocked,
              ),
          ],
        );
        final controller = _controller(
          plan,
          outcome: WavCleanupOutcome(
            failed: ['${ids[0]}.wav：文件已变化'],
            refusedReason: '没有可清理的 WAV',
          ),
        )..afterExecutePlan = blockedWithCandidates;
        await _pumpFiles(tester, controller);
        await _openSheet(tester);

        await tester.tap(selectAll());
        await tester.pumpAndSettle();
        expect(find.text('已选 2 个 · 约 2.9 KB'), findsOneWidget);

        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        await tapDialogCleanup(tester);

        expect(controller.executeCalls, 1);
        expect(
          find.byKey(const ValueKey('wav-cleanup-blocked')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('wav-cleanup-run-result')),
          findsOneWidget,
        );
        expect(find.text('${ids[0]}.wav：文件已变化'), findsOneWidget);
        // Blocked wins over the candidate list: no rows and no enabled action
        // even though the retained selection matches existing candidates.
        for (final id in [ids[0], ids[1]]) {
          expect(
            find.byKey(ValueKey('wav-cleanup-candidate-$id')),
            findsNothing,
          );
        }
        expect(tester.widget<FilledButton>(confirm()).onPressed, isNull);
        final partials = find.byKey(const ValueKey('wav-cleanup-partials'));
        expect(partials, findsOneWidget);
        expect(tester.widget<OutlinedButton>(partials).onPressed, isNull);

        await tester.ensureVisible(confirm());
        await tester.pumpAndSettle();
        await tester.tap(confirm());
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(
          controller.executeCalls,
          1,
          reason: 'a blocked plan must never execute, even with candidates',
        );
      },
    );

    testWidgets('a clean full success closes the sheet with a snackbar', (
      tester,
    ) async {
      final plan = _plan(candidates: [_candidate(wavBytes: 3884)]);
      final controller = _controller(
        plan,
        outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 3884),
      );
      await _pumpFiles(tester, controller);
      await _openSheet(tester);

      await tester.tap(find.byKey(ValueKey('wav-cleanup-candidate-$_fileId')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(confirm());
      await tester.pumpAndSettle();
      await tester.tap(confirm());
      await tester.pumpAndSettle();
      await tapDialogCleanup(tester);

      expect(controller.executeCalls, 1);
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
      expect(find.text('已清理 1 个 WAV，释放 3.8 KB'), findsOneWidget);
    });
  });

  testWidgets('the sheet reports WAV, Opus, partial and encrypted sizes', (
    tester,
  ) async {
    final controller = _controller(
      _plan(
        wavCount: 2,
        wavBytes: 5848,
        opusCount: 2,
        opusBytes: 3232,
        incompleteCount: 1,
        incompleteBytes: 96,
        partialWavCount: 1,
        partialWavBytes: 2048,
        rawOpusCount: 1,
        rawOpusBytes: 480,
        candidates: [_candidate()],
      ),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(find.byKey(const ValueKey('wav-cleanup-stats')), findsOneWidget);
    expect(find.text('本地 WAV 2 个 · 5.7 KB'), findsOneWidget);
    expect(find.text('Opus 2 个 · 3.2 KB'), findsOneWidget);
    expect(find.text('未完成 .opus.incomplete 1 个 · 96 B'), findsOneWidget);
    expect(find.text('未完成 .wav.part 1 个 · 2.0 KB'), findsOneWidget);
    expect(find.text('合计 11.0 KB'), findsOneWidget);
    expect(find.text('加密原始文件 .opus.bin 1 个 · 480 B（不计入合计）'), findsOneWidget);

    // Statistics form their own surfaceAlt group instead of a zero-gap wall:
    // 8 pt padding, 6 pt radius and 2 pt between rows.
    final stats = find.byKey(const ValueKey('wav-cleanup-stats'));
    final statsBox = tester.widget<Container>(stats);
    final statsDecoration = statsBox.decoration! as BoxDecoration;
    expect(statsDecoration.color, AppColors.surfaceAlt);
    expect(statsDecoration.borderRadius, AppRadius.controlBorder);
    expect(statsBox.padding, const EdgeInsets.all(8));
    final statsColumn = tester.widget<Column>(
      find.descendant(of: stats, matching: find.byType(Column)).first,
    );
    expect(statsColumn.spacing, AppSpacing.xxs);
    expect(tester.getTopLeft(stats).dx, AppSpacing.lg);
    expect(
      tester.getTopRight(stats).dx,
      tester.getTopRight(find.byKey(const ValueKey('wav-cleanup-sheet'))).dx -
          AppSpacing.lg,
    );
  });

  // ── stale `.wav.part` / `.opus.part` cleanup (B) ────────────────────
  Finder partialEntry() => find.byKey(const ValueKey('wav-cleanup-partials'));

  Future<void> openPartialDialog(WidgetTester tester) async {
    final entry = partialEntry();
    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('清理未完成文件？'), findsOneWidget);
  }

  testWidgets('stale partial leftovers get their own confirmed entry', (
    tester,
  ) async {
    final controller = _controller(
      _plan(
        candidates: [_candidate()],
        stalePartialCount: 2,
        stalePartialBytes: 5000,
      ),
      partialOutcome: const WavCleanupOutcome(deleted: 2, freedBytes: 5000),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(partialEntry(), findsOneWidget);
    expect(
      find.textContaining('未完成的 .wav.part / .opus.part 2 个'),
      findsOneWidget,
    );

    // Cancelling the confirmation must not delete anything.
    await openPartialDialog(tester);
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('取消')),
    );
    await tester.pumpAndSettle();
    expect(controller.partialCalls, 0);
    expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);

    await openPartialDialog(tester);
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
    );
    await tester.pumpAndSettle();

    expect(controller.partialCalls, 1);
    // The sheet stays open and reports the result inline.
    expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('wav-cleanup-partial-result')),
      findsOneWidget,
    );
    expect(find.text('已清理 2 个，释放 4.9 KB'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('without stale leftovers the partial entry is hidden', (
    tester,
  ) async {
    final controller = _controller(_plan(candidates: [_candidate()]));
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(partialEntry(), findsNothing);
  });

  testWidgets('a refused partial cleanup shows its reason inline', (
    tester,
  ) async {
    final controller = _controller(
      _plan(candidates: [_candidate()], stalePartialCount: 1),
      partialOutcome: const WavCleanupOutcome(refusedReason: '没有可清理的未完成文件'),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    await openPartialDialog(tester);
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
    );
    await tester.pumpAndSettle();

    expect(controller.partialCalls, 1);
    expect(find.text('没有可清理的未完成文件'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('wav-cleanup-partial-failed')),
      findsNothing,
    );
  });

  testWidgets('failed partial deletions are reported separately', (
    tester,
  ) async {
    final controller = _controller(
      _plan(candidates: [_candidate()], stalePartialCount: 1),
      partialOutcome: const WavCleanupOutcome(
        deleted: 1,
        freedBytes: 160,
        failed: ['3701.wav.part'],
      ),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    await openPartialDialog(tester);
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
    );
    await tester.pumpAndSettle();

    expect(find.text('已清理 1 个，释放 160 B'), findsOneWidget);
    expect(find.text('1 个文件未能删除'), findsOneWidget);
  });

  testWidgets('the partial result survives a refreshed empty plan', (
    tester,
  ) async {
    final controller = _controller(
      _plan(
        candidates: [_candidate()],
        stalePartialCount: 1,
        stalePartialBytes: 100,
      ),
      partialOutcome: const WavCleanupOutcome(deleted: 1, freedBytes: 100),
    )..afterPartialPlan = _plan(candidates: [_candidate()]);
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(partialEntry(), findsOneWidget);

    await openPartialDialog(tester);
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
    );
    await tester.pumpAndSettle();

    expect(controller.partialCalls, 1);
    expect(
      partialEntry(),
      findsNothing,
      reason: 'the refreshed inventory has no stale partials left',
    );
    expect(find.text('已清理 1 个，释放 100 B'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('wav-cleanup-partial-result')),
      findsOneWidget,
      reason: 'the result must not vanish with the stale-partial entry',
    );
  });

  testWidgets(
    'a partial cleanup only runs the partial executor and refreshes the plan',
    (tester) async {
      final controller = _controller(
        _plan(
          candidates: [_candidate()],
          stalePartialCount: 1,
          stalePartialBytes: 100,
        ),
        partialOutcome: const WavCleanupOutcome(deleted: 1, freedBytes: 100),
      );
      await _pumpFiles(tester, controller);
      await _openSheet(tester);
      expect(controller.prepareCalls, 1);

      await openPartialDialog(tester);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清理'),
        ),
      );
      await tester.pumpAndSettle();

      expect(controller.partialCalls, 1);
      expect(
        controller.prepareCalls,
        2,
        reason: 'the sheet refreshes the dry-run/stats after deleting',
      );
      expect(
        controller.executeCalls,
        0,
        reason: 'the .part entry must never run the WAV cleanup',
      );
      expect(controller.executedPlan, isNull);
      expect(controller.executedSelection, isNull);
    },
  );

  testWidgets('a blocked state disables the partial entry', (tester) async {
    final controller = _controller(
      _plan(
        blockedReason: '录音正在使用，请结束后再清理',
        skips: [
          const WavCleanupSkip(
            fileId: _fileId,
            path: '/tmp/$_fileId.wav',
            reason: WavCleanupSkipReason.blocked,
          ),
        ],
        stalePartialCount: 2,
        stalePartialBytes: 5000,
      ),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    expect(partialEntry(), findsOneWidget);
    expect(
      tester.widget<OutlinedButton>(partialEntry()).onPressed,
      isNull,
      reason: 'the controller would refuse while recording/transferring',
    );
  });

  testWidgets('a partial cleanup keeps the WAV selection', (tester) async {
    final controller = _controller(
      _plan(
        candidates: [_candidate()],
        stalePartialCount: 1,
        stalePartialBytes: 100,
      ),
      partialOutcome: const WavCleanupOutcome(deleted: 1, freedBytes: 100),
    );
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(row).value, isTrue);

    await openPartialDialog(tester);
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
    );
    await tester.pumpAndSettle();

    expect(controller.partialCalls, 1);
    expect(
      tester.widget<CheckboxListTile>(row).value,
      isTrue,
      reason: 'the reload must intersect the selection with the fresh plan',
    );
    final confirm = tester.widget<FilledButton>(
      find.byKey(const ValueKey('wav-cleanup-confirm')),
    );
    expect(confirm.onPressed, isNotNull);
  });

  testWidgets('the sheet caps its width, cannot be dragged and pins actions', (
    tester,
  ) async {
    final controller = _controller(
      _plan(
        candidates: [
          for (var i = 0; i < 8; i++)
            _candidate(fileId: _fileId + i, label: '周会第 $i 段'),
        ],
      ),
    );
    await _pumpFiles(tester, controller, size: const Size(1100, 700));
    await _openSheet(tester);
    await tester.pumpAndSettle();

    final sheet = find.byKey(const ValueKey('wav-cleanup-sheet'));
    // 12 pt body copy must not run nearly across a 1180 pt window.
    expect(tester.getSize(sheet).width, AppLayout.contentMaxWidth);

    final bottomSheet = tester.widget<BottomSheet>(find.byType(BottomSheet));
    // A drag would close the sheet before partial results can be read.
    expect(bottomSheet.enableDrag, isFalse);
    final shape = bottomSheet.shape! as RoundedRectangleBorder;
    final radius = shape.borderRadius as BorderRadius;
    expect(radius.topLeft, const Radius.circular(AppRadius.popover));
    expect(radius.topRight, const Radius.circular(AppRadius.popover));
    // Only the top corners are rounded; the sheet stays docked to the bottom.
    expect(radius.bottomLeft, Radius.zero);
    expect(radius.bottomRight, Radius.zero);

    // The action row is outside the inventory scroll view: with many
    // candidates and a short window it must not require scrolling the list
    // first.
    final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
    expect(
      find.ancestor(of: confirm, matching: find.byType(SingleChildScrollView)),
      findsNothing,
    );
    expect(confirm.hitTestable(), findsOneWidget);
    expect(tester.getRect(sheet).contains(tester.getCenter(confirm)), isTrue);
    // The inventory itself is still scrollable.
    expect(find.byType(SingleChildScrollView), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the second confirmation scrolls at 2.0x instead of clipping', (
    tester,
  ) async {
    final controller = _controller(_plan(candidates: [_candidate()]));
    await _pumpFiles(
      tester,
      controller,
      size: const Size(390, 600),
      scale: 2.0,
    );
    await _openSheet(tester);

    final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();

    // The pinned action row is reachable without scrolling anywhere.
    await tester.tap(find.byKey(const ValueKey('wav-cleanup-confirm')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(
      tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
      isTrue,
    );
    // Both the sheet warning and the dialog's last sentences stay reachable.
    expect(
      find.textContaining('设备副本可能已被自动删除，本机 Opus 可能是唯一副本。'),
      findsNWidgets(2),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'the partial confirmation is bounded and scrollable at 720x560 / 2x',
    (tester) async {
      final controller = _controller(
        _plan(
          candidates: [_candidate()],
          stalePartialCount: 2,
          stalePartialBytes: 5000,
        ),
      );
      await _pumpFiles(
        tester,
        controller,
        size: const Size(720, 560),
        scale: 2,
        theme: AppTheme.light,
      );
      await _openSheet(tester);

      final entry = find.byKey(const ValueKey('wav-cleanup-partials'));
      await tester.ensureVisible(entry);
      await tester.pumpAndSettle();
      await tester.tap(entry);
      await tester.pumpAndSettle();

      expect(find.text('清理未完成文件？'), findsOneWidget);
      expect(find.textContaining('不会删除 .opus.incomplete'), findsOneWidget);
      final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
      expect(dialog.scrollable, isTrue);
      final scroll = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(SingleChildScrollView),
      );
      expect(scroll, findsOneWidget);
      // The global dialog theme keeps the consent text inside the 440 pt
      // content column even at the minimum 720 × 560 window and 2× text.
      expect(tester.getSize(scroll).width, AppLayout.dialogMaxWidth);
      // Both actions stay visible and inside the viewport.
      for (final label in const ['取消', '清理']) {
        final action = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(label),
        );
        expect(action, findsOneWidget);
        expect(tester.getRect(action).bottom, lessThan(560));
      }
      await tester.drag(scroll, const Offset(0, -120));
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('truncated candidate rows keep their full text in tooltips', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    const longTitle =
        '产品周会：关于下一代录音设备的用户体验、连接稳定性与录音保留策略的复盘会议记录';
    final candidate = _candidate(
      label: longTitle,
      wavBytes: 44 + 1920 * 50000,
    );
    final controller = _controller(
      _plan(wavCount: 1, wavBytes: candidate.wavBytes, candidates: [candidate]),
    );
    await _pumpFiles(
      tester,
      controller,
      size: const Size(360, 740),
      scale: 2,
      disableAnimations: true,
    );
    await _openSheet(tester);

    final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
    expect(row, findsOneWidget);
    final rowTexts = find.descendant(of: row, matching: find.byType(Text));
    expect(rowTexts, findsNWidgets(2));
    final titleFinder = find.descendant(
      of: row,
      matching: find.text(longTitle),
    );
    expect(titleFinder, findsOneWidget);
    final subtitleFinder = find.descendant(
      of: row,
      matching: find.byWidgetPredicate(
        (widget) => widget is Text && widget.data != longTitle,
      ),
    );
    expect(subtitleFinder, findsOneWidget);
    final subtitle = tester.widget<Text>(subtitleFinder).data!;

    for (final (finder, expected) in [
      (titleFinder, longTitle),
      (subtitleFinder, subtitle),
    ]) {
      final text = tester.widget<Text>(finder);
      expect(text.maxLines, 1);
      expect(text.overflow, TextOverflow.ellipsis);
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      expect(
        paragraph.didExceedMaxLines,
        isTrue,
        reason: 'the row must actually truncate at 360 px / 2x for $expected',
      );
      final tooltipFinder = find.ancestor(
        of: finder,
        matching: find.byType(Tooltip),
      );
      expect(tooltipFinder, findsOneWidget);
      final tooltip = tester.widget<Tooltip>(tooltipFinder);
      expect(tooltip.message, expected);
      expect(
        tooltip.excludeFromSemantics,
        isTrue,
        reason: 'the row label must stay the semantic name, not a tooltip',
      );
      final data = tester.getSemantics(finder).getSemanticsData();
      expect(data.label, contains(expected));
      expect(data.tooltip, isEmpty);
    }

    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(row).value, isTrue);
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('the loading spinner is static when animations are reduced', (
    tester,
  ) async {
    final plan = _plan(candidates: [_candidate()]);
    final controller = _controller(plan);
    final gate = Completer<WavCleanupPlan>();
    controller.prepareGate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(plan);
    });
    await _pumpFiles(tester, controller, disableAnimations: true);
    await tester.tap(find.byKey(const ValueKey('wav-storage-details')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: 'reduced motion must stop the loading spinner from ticking',
    );
    expect(tester.takeException(), isNull);

    gate.complete(plan);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('wav-cleanup-candidate-$_fileId')),
      findsOneWidget,
    );
  });

  testWidgets('the loading spinner keeps ticking with normal motion', (
    tester,
  ) async {
    final plan = _plan(candidates: [_candidate()]);
    final controller = _controller(plan);
    final gate = Completer<WavCleanupPlan>();
    controller.prepareGate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(plan);
    });
    await _pumpFiles(tester, controller);
    await tester.tap(find.byKey(const ValueKey('wav-storage-details')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);

    gate.complete(plan);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('wav-cleanup-candidate-$_fileId')),
      findsOneWidget,
    );
  });

  testWidgets('the running progress bar is static when animations are reduced', (
    tester,
  ) async {
    final plan = _plan(
      wavCount: 1,
      wavBytes: 1000,
      candidates: [_candidate(wavBytes: 1000)],
    );
    final controller = _controller(
      plan,
      outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 1000),
    );
    final gate = Completer<void>();
    controller.executeGate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await _pumpFiles(tester, controller, disableAnimations: true);
    await _openSheet(tester);

    final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
    await tester.ensureVisible(confirm);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('正在清理，请勿退出…'), findsOneWidget);
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: 'reduced motion must stop the progress bar from ticking',
    );
    expect(tester.takeException(), isNull);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
  });

  testWidgets('the running progress bar keeps ticking with normal motion', (
    tester,
  ) async {
    final plan = _plan(
      wavCount: 1,
      wavBytes: 1000,
      candidates: [_candidate(wavBytes: 1000)],
    );
    final controller = _controller(
      plan,
      outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 1000),
    );
    final gate = Completer<void>();
    controller.executeGate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await _pumpFiles(tester, controller);
    await _openSheet(tester);

    final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
    await tester.ensureVisible(confirm);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));

    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
  });

  testWidgets(
    'Tab reaches a candidate, Space toggles it and Escape closes an idle sheet '
    'without deleting',
    (tester) async {
      final controller = _controller(
        _plan(wavCount: 1, wavBytes: 1000, candidates: [_candidate(wavBytes: 1000)]),
      );
      await _pumpFiles(tester, controller, disableAnimations: true);
      await _openSheet(tester);

      final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await _tabTo(tester, row);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(row).value, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
      expect(controller.executeCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a running batch blocks Escape and disables both actions',
    (tester) async {
      final controller = _controller(
        _plan(
          wavCount: 1,
          wavBytes: 1000,
          candidates: [_candidate(wavBytes: 1000)],
        ),
        outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 1000),
      );
      final gate = Completer<void>();
      controller.executeGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      await _pumpFiles(tester, controller, disableAnimations: true);
      await _openSheet(tester);

      final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: find.byType(AlertDialog), matching: find.text('清理')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('正在清理，请勿退出…'), findsOneWidget);
      final popScope = tester.widget<PopScope>(
        find.ancestor(
          of: find.byKey(const ValueKey('wav-cleanup-sheet')),
          matching: find.byType(PopScope),
        ),
      );
      expect(popScope.canPop, isFalse);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const ValueKey('wav-cleanup-cancel')),
            )
            .onPressed,
        isNull,
      );
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsOneWidget);
      expect(controller.executeCalls, 1);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('the sheet fits 320x740 at 2x and keeps the action row usable', (
    tester,
  ) async {
    final controller = _controller(
      _plan(wavCount: 1, wavBytes: 1000, candidates: [_candidate(wavBytes: 1000)]),
    );
    await _pumpFiles(
      tester,
      controller,
      size: const Size(320, 740),
      scale: 2,
      disableAnimations: true,
    );
    await _openSheet(tester);
    expect(tester.takeException(), isNull);

    final sheet = find.byKey(const ValueKey('wav-cleanup-sheet'));
    final sheetRect = tester.getRect(sheet);
    expect(sheetRect.left, greaterThanOrEqualTo(0));
    expect(sheetRect.right, lessThanOrEqualTo(320));
    expect(sheetRect.bottom, lessThanOrEqualTo(740));

    final cancel = find.byKey(const ValueKey('wav-cleanup-cancel'));
    final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
    for (final action in [cancel, confirm]) {
      expect(action.hitTestable(), findsOneWidget);
      final rect = tester.getRect(action);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(320));
      expect(rect.bottom, lessThanOrEqualTo(740));
    }

    final row = find.byKey(ValueKey('wav-cleanup-candidate-$_fileId'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(
      tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
      isTrue,
    );
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('取消')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(controller.executeCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'WAV cleanup updates the cross-tab selection badge for remaining selections',
    (tester) async {
      const other = '/tmp/1783917000.opus';
      final controller = _ReplacingCleanupController(
        plan: _plan(candidates: [_candidate()]),
        wavBreakdown: const WavStorageBreakdown(
          count: 2,
          bytes: 5848,
          reclaimableCount: 1,
          reclaimableBytes: 3884,
        ),
      )
        ..connected = true
        ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
      addTearDown(controller.dispose);
      await _pumpFiles(tester, controller);
      controller.exportedPaths = ['/tmp/$_fileId.wav', other];
      controller.localPathsByFileId
        ..clear()
        ..[_fileId] = '/tmp/$_fileId.wav'
        ..[1783917000] = other;
      controller.notifyListeners();
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);

      await _openSheet(tester);
      final candidate = find.byKey(
        ValueKey('wav-cleanup-candidate-$_fileId'),
      );
      await tester.ensureVisible(candidate);
      await tester.pumpAndSettle();
      await tester.tap(candidate);
      await tester.pumpAndSettle();
      final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清理'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
      expect(controller.exportedPaths, ['/tmp/$_fileId.opus', other]);
      expect(find.text('已选 1 项'), findsOneWidget);

      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      final pill = find.byKey(
        const ValueKey('tab-local-selection-indicator'),
      );
      expect(pill, findsOneWidget);
      expect(
        find.descendant(of: pill, matching: find.text('1')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'WAV cleanup drops a stale-only selection and removes the cross-tab badge',
    (tester) async {
      final controller = _ReplacingCleanupController(
        plan: _plan(candidates: [_candidate()]),
        wavBreakdown: const WavStorageBreakdown(
          count: 1,
          bytes: 3884,
          reclaimableCount: 1,
          reclaimableBytes: 3884,
        ),
      )
        ..connected = true
        ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
      addTearDown(controller.dispose);
      await _pumpFiles(tester, controller);

      await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);

      await _openSheet(tester);
      final candidate = find.byKey(
        ValueKey('wav-cleanup-candidate-$_fileId'),
      );
      await tester.ensureVisible(candidate);
      await tester.pumpAndSettle();
      await tester.tap(candidate);
      await tester.pumpAndSettle();
      final confirm = find.byKey(const ValueKey('wav-cleanup-confirm'));
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('清理'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('wav-cleanup-sheet')), findsNothing);
      expect(controller.exportedPaths, ['/tmp/$_fileId.opus']);
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsNothing,
      );

      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('tab-local-selection-indicator')),
        findsNothing,
      );
      await tester.tap(find.text('本地 (1)'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );
}

class _ReplacingCleanupController extends _FakeCleanupController {
  _ReplacingCleanupController({
    required super.plan,
    required super.wavBreakdown,
  }) : super(outcome: const WavCleanupOutcome(deleted: 1, freedBytes: 3884));

  @override
  Future<WavCleanupOutcome> executeWavCleanup(
    WavCleanupPlan plan, {
    Set<int>? selectedWavFileIds,
  }) async {
    final outcome = await super.executeWavCleanup(
      plan,
      selectedWavFileIds: selectedWavFileIds,
    );
    if (outcome.deleted <= 0) return outcome;
    final cleanedIds =
        selectedWavFileIds ??
        plan.candidates.map((candidate) => candidate.fileId).toSet();
    final nextPaths = <String>[];
    for (final path in exportedPaths) {
      final id = _exportPathId(path);
      if (path.endsWith('.wav') && id != null && cleanedIds.contains(id)) {
        nextPaths.add('${path.substring(0, path.length - 4)}.opus');
      } else {
        nextPaths.add(path);
      }
    }
    exportedPaths = nextPaths;
    localPathsByFileId.clear();
    for (final path in nextPaths) {
      final id = _exportPathId(path);
      if (id != null) localPathsByFileId[id] = path;
    }
    notifyListeners();
    return outcome;
  }
}

int? _exportPathId(String path) {
  final name = path.split('/').last;
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  return int.tryParse(stem);
}

bool _focusWithin(Finder finder) {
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

Future<void> _tabTo(WidgetTester tester, Finder target, {int max = 30}) async {
  for (var i = 0; i < max; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus never reached $target within $max Tab presses');
}
