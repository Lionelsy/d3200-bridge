import 'dart:typed_data';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/ui/widgets/wav_cleanup_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import '../support/localized_app.dart';

/// Outside the plausible timestamp range, so the row shows the localized
/// "date unknown" placeholder.
const int _unknownDateId = 123;

WavCleanupCandidate _candidate({
  int fileId = _unknownDateId,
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
  int stalePartialCount = 0,
  int stalePartialBytes = 0,
  List<WavCleanupCandidate> candidates = const [],
}) => WavCleanupPlan(
  wavCount: 2,
  wavBytes: 5848,
  opusCount: 0,
  opusBytes: 0,
  incompleteCount: 0,
  incompleteBytes: 0,
  partialWavCount: 0,
  partialWavBytes: 0,
  rawOpusCount: 0,
  rawOpusBytes: 0,
  stalePartialCount: stalePartialCount,
  stalePartialBytes: stalePartialBytes,
  candidates: candidates,
  skips: const [],
);

class _CleanupController extends RecorderController {
  _CleanupController(this.plan) : super(loadPersistedState: false);

  final WavCleanupPlan plan;
  bool failPrepare = false;
  int prepareCalls = 0;

  @override
  Future<WavCleanupPlan> prepareWavCleanup() async {
    prepareCalls++;
    if (failPrepare) throw StateError('scan failed');
    return plan;
  }

  @override
  Future<WavCleanupOutcome> executeWavCleanup(
    WavCleanupPlan plan, {
    Set<int>? selectedWavFileIds,
  }) async => const WavCleanupOutcome();

  @override
  Future<WavCleanupOutcome> executePartialCleanup() async =>
      const WavCleanupOutcome();
}

Future<void> _pumpSheet(
  WidgetTester tester,
  _CleanupController controller,
  AppLocale locale,
) async {
  await pumpLocalized(
    tester,
    Scaffold(body: WavCleanupSheet(controller: controller)),
    locale: locale,
    controller: controller,
    size: const Size(720, 1600),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final en = lookupAppLocalizations(const Locale('en'));
  final zh = lookupAppLocalizations(const Locale('zh'));

  testWidgets('Chinese cleanup sheet keeps its exact copy and confirm dialog', (
    tester,
  ) async {
    final controller = _CleanupController(
      _plan(
        stalePartialCount: 2,
        stalePartialBytes: 2048,
        candidates: [_candidate()],
      ),
    );
    addTearDown(controller.dispose);
    await _pumpSheet(tester, controller, AppLocale.zh);

    final size = StorageSummary.formatBytes(3884);
    expect(find.text('清理 WAV 副本'), findsOneWidget);
    expect(
      find.text('设备副本可能已被自动删除，本机 Opus 可能是唯一副本。'),
      findsOneWidget,
    );
    expect(find.text('可清理 1 个 · 约 $size'), findsOneWidget);
    expect(
      find.text('扫描结果；执行时会重新校验每个文件，不匹配的会保留。'),
      findsOneWidget,
    );
    expect(find.text('勾选要清理的 WAV（默认不选）：'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('清空'), findsOneWidget);
    expect(find.text('周会'), findsOneWidget);
    expect(find.text('日期未知 · 00:00 · $size'), findsOneWidget);
    expect(
      find.text(
        '未完成的 .wav.part / .opus.part 2 个 · '
        '${StorageSummary.formatBytes(2048)}（闲置超过 10 分钟）',
      ),
      findsOneWidget,
    );
    expect(find.text('清理未完成文件（.part）'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('清理'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('wav-cleanup-select-all')));
    await tester.pump();
    expect(find.text('已选 1 个 · 约 $size'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('wav-cleanup-confirm')));
    await tester.pumpAndSettle();

    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.text('删除这些 WAV？')),
      findsOneWidget,
    );
    final body = zh.wavCleanupDeleteDialogBody(1, size);
    expect(
      find.descendant(of: dialog, matching: find.text(body)),
      findsOneWidget,
    );
    expect(body, contains('将永久删除选中的 1 个 WAV'));
    expect(
      find.descendant(of: dialog, matching: find.text('取消')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text('清理')),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: dialog, matching: find.text('取消')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('English cleanup sheet renders the generated English copy', (
    tester,
  ) async {
    final controller = _CleanupController(
      _plan(
        stalePartialCount: 2,
        stalePartialBytes: 2048,
        candidates: [_candidate()],
      ),
    );
    addTearDown(controller.dispose);
    await _pumpSheet(tester, controller, AppLocale.en);

    final size = StorageSummary.formatBytes(3884);
    expect(find.text(en.wavCleanupTitle), findsOneWidget);
    expect(find.text(en.wavCleanupIntro), findsOneWidget);
    expect(find.text(en.wavCleanupDeviceWarning), findsOneWidget);
    expect(find.text(en.wavCleanupReclaimableSummary(1, size)), findsOneWidget);
    expect(find.text(en.wavCleanupScanNote), findsOneWidget);
    expect(find.text(en.wavCleanupSelectPrompt), findsOneWidget);
    expect(find.text(en.librarySelectAll), findsOneWidget);
    expect(find.text(en.libraryClearSelection), findsOneWidget);
    expect(
      find.text(
        '${en.wavCleanupDateUnknown} · 00:00 · $size',
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        en.wavCleanupStalePartialsStats(
          2,
          StorageSummary.formatBytes(2048),
        ),
      ),
      findsOneWidget,
    );
    expect(find.text(en.wavCleanupPartialsButton), findsOneWidget);
    expect(find.text(en.commonCancel), findsOneWidget);
    expect(find.text(en.wavCleanupConfirm), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('wav-cleanup-select-all')));
    await tester.pump();
    expect(
      find.text(en.wavCleanupSelectedTotal(1, size)),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('wav-cleanup-confirm')));
    await tester.pumpAndSettle();

    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(en.wavCleanupDeleteDialogTitle),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(en.wavCleanupDeleteDialogBody(1, size)),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text(en.commonCancel)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(en.wavCleanupConfirm),
      ),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: dialog, matching: find.text(en.commonCancel)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('English load failure shows the localized error and rescan', (
    tester,
  ) async {
    final controller = _CleanupController(_plan(candidates: const []))
      ..failPrepare = true;
    addTearDown(controller.dispose);
    await _pumpSheet(tester, controller, AppLocale.en);

    expect(find.byKey(const ValueKey('wav-cleanup-load-error')), findsOneWidget);
    expect(find.text(en.wavCleanupLoadFailed), findsOneWidget);
    expect(find.text(en.wavCleanupLoadErrorHint), findsOneWidget);
    expect(find.text(en.wavCleanupRescan), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
