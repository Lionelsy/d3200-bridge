// Pure Wi-Fi export result summary: headline token precedence, result phase,
// kind/tone/counts, the rejectedPaths fallback, terminal-only network stage,
// the next-step/retryable matrix, the defensive unverified failure and the
// new message tokens. No widgets, files or services are involved.

import 'dart:ui' show Locale;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const statuses = <(String, WifiExportFileStatus)>[
    ('i.opus', WifiExportFileStatus.integrityFailed),
    ('w.opus', WifiExportFileStatus.wavConversionFailed),
    ('o.opus', WifiExportFileStatus.ownershipUnconfirmed),
    ('m.opus', WifiExportFileStatus.missingOrUnusable),
  ];

  List<WifiExportFileOutcome> outcomesForMask(int mask) =>
      <WifiExportFileOutcome>[
        for (var bit = 0; bit < statuses.length; bit++)
          if (mask & (1 << bit) != 0)
            WifiExportFileOutcome(
              fileName: statuses[bit].$1,
              status: statuses[bit].$2,
            ),
      ];

  String labelForMask(int mask) {
    final names = <String>[
      for (var bit = 0; bit < statuses.length; bit++)
        if (mask & (1 << bit) != 0) statuses[bit].$2.name,
    ];
    return names.isEmpty ? 'none' : names.join('+');
  }

  test('error token table follows the merged headline precedence', () {
    for (var mask = 0; mask < 16; mask++) {
      final outcomes = outcomesForMask(mask);
      final label = labelForMask(mask);
      final hasI = mask & 1 != 0;
      final hasW = mask & 2 != 0;
      final hasO = mask & 4 != 0;
      final hasM = mask & 8 != 0;
      for (final saved in const <int>[0, 1]) {
        for (final attempted in const <int>[0, 2]) {
          final summary = summarizeWifiExportResult(
            verified: true,
            attemptedCount: attempted,
            savedPaths: saved == 0
                ? const <String>[]
                : const <String>['/exports/saved.opus'],
            rejectedPaths: <String>[for (final o in outcomes) o.fileName],
            outcomes: outcomes,
            progress: const ExportProgress(phase: ExportPhase.done),
            restoreUnconfirmed: false,
          );
          final reason = 'statuses=$label saved=$saved attempted=$attempted';
          final UserMessage? expectedToken;
          if (hasO) {
            expectedToken = M.exportOwnershipUnconfirmed;
          } else if (hasI && hasW) {
            expectedToken = M.exportWavConversionPartial;
          } else if (hasI) {
            expectedToken = M.exportIntegrityFailed;
          } else if (hasM) {
            expectedToken = M.exportMissingOrUnusable;
          } else if (hasW) {
            expectedToken = M.exportWavConversionFailed;
          } else if (saved == 0 && attempted == 2) {
            expectedToken = M.exportNoUsableFiles;
          } else {
            expectedToken = null;
          }
          if (expectedToken == null) {
            expect(summary.errorToken, isNull, reason: reason);
          } else {
            expect(
              identical(summary.errorToken, expectedToken),
              isTrue,
              reason:
                  '$reason: expected ${expectedToken.key}, '
                  'got ${summary.errorToken?.key}',
            );
          }
          if (!summary.hasIntegrityFailure) {
            expect(
              identical(summary.errorToken, M.exportIntegrityFailed),
              isFalse,
              reason: '$reason: integrity wording without an integrity failure',
            );
            expect(
              identical(summary.errorToken, M.exportWavConversionPartial),
              isFalse,
              reason:
                  '$reason: partial integrity wording without an integrity failure',
            );
          }
          if (identical(summary.errorToken, M.exportIntegrityFailed) ||
              identical(summary.errorToken, M.exportWavConversionPartial)) {
            expect(
              summary.hasIntegrityFailure,
              isTrue,
              reason: '$reason: integrity token requires an integrity failure',
            );
          }
        }
      }
    }
  });

  test(
    'result phase is error only when nothing was saved and targets existed',
    () {
      for (var mask = 0; mask < 16; mask++) {
        final outcomes = outcomesForMask(mask);
        final label = labelForMask(mask);
        for (final saved in const <int>[0, 1]) {
          for (final attempted in const <int>[0, 2]) {
            final summary = summarizeWifiExportResult(
              verified: true,
              attemptedCount: attempted,
              savedPaths: saved == 0
                  ? const <String>[]
                  : const <String>['/exports/saved.opus'],
              rejectedPaths: <String>[for (final o in outcomes) o.fileName],
              outcomes: outcomes,
              progress: const ExportProgress(phase: ExportPhase.done),
              restoreUnconfirmed: false,
            );
            final expected = saved == 0 && attempted > 0
                ? ExportPhase.error
                : ExportPhase.done;
            expect(
              summary.resultPhase,
              expected,
              reason: 'statuses=$label saved=$saved attempted=$attempted',
            );
          }
        }
      }
    },
  );

  test('kind, tone, counts and flags derive from saved paths and outcomes', () {
    const integrity = WifiExportFileOutcome(
      fileName: 'i.opus',
      status: WifiExportFileStatus.integrityFailed,
    );
    const wav = WifiExportFileOutcome(
      fileName: 'w.opus',
      status: WifiExportFileStatus.wavConversionFailed,
    );
    const ownership = WifiExportFileOutcome(
      fileName: 'o.opus',
      status: WifiExportFileStatus.ownershipUnconfirmed,
    );
    const missing = WifiExportFileOutcome(
      fileName: 'm.opus',
      status: WifiExportFileStatus.missingOrUnusable,
    );

    WifiExportResultSummary build({
      required bool verified,
      required int attempted,
      required List<String> saved,
      required List<WifiExportFileOutcome> outcomes,
      ExportProgress progress = const ExportProgress(phase: ExportPhase.done),
    }) => summarizeWifiExportResult(
      verified: verified,
      attemptedCount: attempted,
      savedPaths: saved,
      rejectedPaths: <String>[for (final o in outcomes) o.fileName],
      outcomes: outcomes,
      progress: progress,
      restoreUnconfirmed: false,
    );

    final allSaved = build(
      verified: true,
      attempted: 1,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[],
    );
    expect(allSaved.kind, WifiExportResultKind.allSaved);
    expect(allSaved.tone, WifiExportResultTone.success);
    expect(allSaved.savedCount, 1);
    expect(allSaved.unsavedCount, 0);
    expect(allSaved.attemptedCount, 1);
    expect(allSaved.diagnostics, isEmpty);
    expect(allSaved.hasDiagnostics, isFalse);
    expect(allSaved.counts, isEmpty);
    expect(allSaved.countOf(WifiExportFileStatus.integrityFailed), 0);

    final partial = build(
      verified: true,
      attempted: 2,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[integrity],
    );
    expect(partial.kind, WifiExportResultKind.partial);
    expect(partial.tone, WifiExportResultTone.caution);
    expect(partial.savedCount, 1);
    expect(partial.unsavedCount, 1);
    expect(partial.hasDiagnostics, isTrue);
    expect(partial.hasIntegrityFailure, isTrue);
    expect(partial.hasWavConversionFailure, isFalse);
    expect(partial.hasOwnershipUnconfirmed, isFalse);
    expect(partial.hasMissingOrUnusable, isFalse);
    expect(partial.diagnostics, const <WifiExportFileOutcome>[integrity]);
    expect(partial.counts, const <WifiExportFileStatus, int>{
      WifiExportFileStatus.integrityFailed: 1,
    });

    final failed = build(
      verified: true,
      attempted: 1,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[integrity],
    );
    expect(failed.kind, WifiExportResultKind.failed);
    expect(failed.tone, WifiExportResultTone.error);
    expect(failed.savedCount, 0);
    expect(failed.unsavedCount, 1);

    final none = build(
      verified: false,
      attempted: 0,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[],
      progress: const ExportProgress(phase: ExportPhase.idle),
    );
    expect(none.kind, WifiExportResultKind.none);
    expect(none.tone, WifiExportResultTone.caution);
    expect(none.savedCount, 0);
    expect(none.unsavedCount, 0);
    expect(none.diagnostics, isEmpty);
    expect(none.counts, isEmpty);

    final unverifiedError = build(
      verified: false,
      attempted: 0,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[],
      progress: const ExportProgress(phase: ExportPhase.error, error: 'failed'),
    );
    expect(unverifiedError.kind, WifiExportResultKind.failed);
    expect(unverifiedError.tone, WifiExportResultTone.error);

    WifiExportResultSummary failedWith(List<WifiExportFileOutcome> outcomes) =>
        build(
          verified: true,
          attempted: outcomes.length,
          saved: const <String>[],
          outcomes: outcomes,
        );
    expect(
      failedWith(const <WifiExportFileOutcome>[ownership]).kind,
      WifiExportResultKind.failed,
    );
    expect(
      failedWith(const <WifiExportFileOutcome>[ownership]).tone,
      WifiExportResultTone.caution,
      reason: 'ownership-only failure is a cautious, not an error, tone',
    );
    expect(
      failedWith(const <WifiExportFileOutcome>[ownership, wav]).tone,
      WifiExportResultTone.caution,
      reason:
          'a WAV conversion failure does not turn ownership-only into error',
    );
    expect(
      failedWith(const <WifiExportFileOutcome>[ownership, integrity]).tone,
      WifiExportResultTone.error,
    );
    expect(
      failedWith(const <WifiExportFileOutcome>[ownership, missing]).tone,
      WifiExportResultTone.error,
    );
    expect(
      failedWith(const <WifiExportFileOutcome>[integrity]).tone,
      WifiExportResultTone.error,
    );
    expect(
      failedWith(const <WifiExportFileOutcome>[wav]).tone,
      WifiExportResultTone.error,
    );
    expect(
      failedWith(const <WifiExportFileOutcome>[missing]).tone,
      WifiExportResultTone.error,
    );

    final counted = build(
      verified: true,
      attempted: 6,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[
        WifiExportFileOutcome(
          fileName: 'i1.opus',
          status: WifiExportFileStatus.integrityFailed,
        ),
        WifiExportFileOutcome(
          fileName: 'i2.opus',
          status: WifiExportFileStatus.integrityFailed,
        ),
        WifiExportFileOutcome(
          fileName: 'w.opus',
          status: WifiExportFileStatus.wavConversionFailed,
        ),
        WifiExportFileOutcome(
          fileName: 'o.opus',
          status: WifiExportFileStatus.ownershipUnconfirmed,
        ),
        WifiExportFileOutcome(
          fileName: 'm.opus',
          status: WifiExportFileStatus.missingOrUnusable,
        ),
      ],
    );
    expect(counted.counts, const <WifiExportFileStatus, int>{
      WifiExportFileStatus.integrityFailed: 2,
      WifiExportFileStatus.wavConversionFailed: 1,
      WifiExportFileStatus.ownershipUnconfirmed: 1,
      WifiExportFileStatus.missingOrUnusable: 1,
    });
    expect(
      counted.unsavedCount,
      4,
      reason:
          'integrity (2) + ownership (1) + missing (1); WAV failure is saved',
    );
    expect(counted.countOf(WifiExportFileStatus.missingOrUnusable), 1);
    expect(counted.hasIntegrityFailure, isTrue);
    expect(counted.hasWavConversionFailure, isTrue);
    expect(counted.hasOwnershipUnconfirmed, isTrue);
    expect(counted.hasMissingOrUnusable, isTrue);

    final onlyIntegrity = build(
      verified: true,
      attempted: 3,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[
        WifiExportFileOutcome(
          fileName: 'i1.opus',
          status: WifiExportFileStatus.integrityFailed,
        ),
        WifiExportFileOutcome(
          fileName: 'i2.opus',
          status: WifiExportFileStatus.integrityFailed,
        ),
      ],
    );
    expect(onlyIntegrity.counts, const <WifiExportFileStatus, int>{
      WifiExportFileStatus.integrityFailed: 2,
    });
    expect(
      onlyIntegrity.counts.containsKey(
        WifiExportFileStatus.wavConversionFailed,
      ),
      isFalse,
    );
    expect(
      onlyIntegrity.counts.containsKey(
        WifiExportFileStatus.ownershipUnconfirmed,
      ),
      isFalse,
    );
    expect(
      onlyIntegrity.counts.containsKey(WifiExportFileStatus.missingOrUnusable),
      isFalse,
    );
    expect(
      () => counted.counts[WifiExportFileStatus.integrityFailed] = 99,
      throwsUnsupportedError,
      reason: 'counts is unmodifiable',
    );
    expect(
      () => onlyIntegrity.diagnostics.add(wav),
      throwsUnsupportedError,
      reason: 'diagnostics is unmodifiable',
    );

    final wavOnly = build(
      verified: true,
      attempted: 1,
      saved: const <String>['/exports/w.opus'],
      outcomes: const <WifiExportFileOutcome>[wav],
    );
    expect(wavOnly.kind, WifiExportResultKind.partial);
    expect(wavOnly.tone, WifiExportResultTone.caution);
    expect(wavOnly.savedCount, 1);
    expect(
      wavOnly.unsavedCount,
      0,
      reason: 'wavConversionFailed is not unsaved',
    );
    expect(wavOnly.hasDiagnostics, isTrue);
    expect(wavOnly.hasWavConversionFailure, isTrue);
    expect(wavOnly.counts, const <WifiExportFileStatus, int>{
      WifiExportFileStatus.wavConversionFailed: 1,
    });
  });

  test(
    'rejectedPaths fallback is missingOrUnusable and never integrity wording',
    () {
      const integrityCopy = '未通过完整性校验，请重新导出。';
      final zh = lookupAppLocalizations(const Locale('zh'));
      const expectedFallback = WifiExportFileOutcome(
        fileName: 'a.opus',
        status: WifiExportFileStatus.missingOrUnusable,
      );

      final fallback = summarizeWifiExportResult(
        verified: true,
        attemptedCount: 2,
        savedPaths: const <String>['/exports/ok.opus'],
        rejectedPaths: const <String>['a.opus'],
        outcomes: const <WifiExportFileOutcome>[],
        progress: const ExportProgress(
          phase: ExportPhase.done,
          error: integrityCopy,
        ),
        restoreUnconfirmed: false,
      );
      expect(fallback.diagnostics, const <WifiExportFileOutcome>[
        expectedFallback,
      ]);
      expect(
        identical(fallback.errorToken, M.exportMissingOrUnusable),
        isTrue,
        reason:
            'rejectedPaths without outcomes map to the missingOrUnusable token',
      );
      expect(fallback.errorToken!.text(zh), '文件未能保存到本机，请重新导出。');
      expect(fallback.errorToken!.text(zh), isNot(contains('未通过完整性校验')));
      expect(fallback.hasMissingOrUnusable, isTrue);
      expect(fallback.hasIntegrityFailure, isFalse);
      expect(fallback.hasWavConversionFailure, isFalse);
      expect(fallback.hasOwnershipUnconfirmed, isFalse);
      expect(fallback.counts, const <WifiExportFileStatus, int>{
        WifiExportFileStatus.missingOrUnusable: 1,
      });
      expect(fallback.unsavedCount, 1);
      expect(fallback.kind, WifiExportResultKind.partial);
      expect(fallback.detailText, isNull);

      final allRejected = summarizeWifiExportResult(
        verified: true,
        attemptedCount: 1,
        savedPaths: const <String>[],
        rejectedPaths: const <String>['a.opus'],
        outcomes: const <WifiExportFileOutcome>[],
        progress: const ExportProgress(
          phase: ExportPhase.error,
          error: integrityCopy,
        ),
        restoreUnconfirmed: false,
      );
      expect(allRejected.diagnostics, const <WifiExportFileOutcome>[
        expectedFallback,
      ]);
      expect(
        identical(allRejected.errorToken, M.exportMissingOrUnusable),
        isTrue,
      );
      expect(allRejected.hasIntegrityFailure, isFalse);
      expect(allRejected.kind, WifiExportResultKind.failed);
      expect(
        allRejected.detailText,
        isNull,
        reason: 'progress.error is never read when diagnostics are present',
      );
      expect(allRejected.errorToken!.text(zh), isNot(contains('未通过完整性校验')));
    },
  );

  test('network stage maps only terminal stages and stays separate from the recording verdict', () {
    const terminal = <WifiAutoJoinStage>[
      WifiAutoJoinStage.restored,
      WifiAutoJoinStage.left,
      WifiAutoJoinStage.attention,
    ];
    const nonTerminal = <WifiAutoJoinStage?>[
      null,
      WifiAutoJoinStage.starting,
      WifiAutoJoinStage.joining,
      WifiAutoJoinStage.connected,
      WifiAutoJoinStage.leaving,
      WifiAutoJoinStage.restoring,
    ];

    for (final stage in nonTerminal) {
      final summary = summarizeWifiExportResult(
        verified: true,
        attemptedCount: 1,
        savedPaths: const <String>['/exports/a.opus'],
        rejectedPaths: const <String>[],
        outcomes: const <WifiExportFileOutcome>[],
        progress: ExportProgress(phase: ExportPhase.done, autoJoinStage: stage),
        restoreUnconfirmed: false,
      );
      expect(
        summary.networkStage,
        isNull,
        reason: 'stage $stage is not a terminal network result',
      );
    }

    for (final stage in terminal) {
      final summary = summarizeWifiExportResult(
        verified: true,
        attemptedCount: 1,
        savedPaths: const <String>['/exports/a.opus'],
        rejectedPaths: const <String>[],
        outcomes: const <WifiExportFileOutcome>[],
        progress: ExportProgress(phase: ExportPhase.done, autoJoinStage: stage),
        restoreUnconfirmed: true,
      );
      expect(summary.networkStage, stage);
      expect(summary.restoreUnconfirmed, isTrue);
    }

    final confirmed = summarizeWifiExportResult(
      verified: true,
      attemptedCount: 1,
      savedPaths: const <String>['/exports/a.opus'],
      rejectedPaths: const <String>[],
      outcomes: const <WifiExportFileOutcome>[],
      progress: const ExportProgress(
        phase: ExportPhase.done,
        autoJoinStage: WifiAutoJoinStage.restored,
      ),
      restoreUnconfirmed: false,
    );
    expect(confirmed.restoreUnconfirmed, isFalse);

    const outcome = WifiExportFileOutcome(
      fileName: 'i.opus',
      status: WifiExportFileStatus.integrityFailed,
    );
    final verdicts = <(List<String>, List<WifiExportFileOutcome>)>[
      (const <String>['/exports/a.opus'], const <WifiExportFileOutcome>[]),
      (const <String>[], const <WifiExportFileOutcome>[outcome]),
      (
        const <String>['/exports/a.opus'],
        const <WifiExportFileOutcome>[outcome],
      ),
    ];
    for (final (saved, outcomes) in verdicts) {
      final withoutStage = summarizeWifiExportResult(
        verified: true,
        attemptedCount: 2,
        savedPaths: saved,
        rejectedPaths: <String>[for (final o in outcomes) o.fileName],
        outcomes: outcomes,
        progress: const ExportProgress(phase: ExportPhase.done),
        restoreUnconfirmed: false,
      );
      final withAttention = summarizeWifiExportResult(
        verified: true,
        attemptedCount: 2,
        savedPaths: saved,
        rejectedPaths: <String>[for (final o in outcomes) o.fileName],
        outcomes: outcomes,
        progress: const ExportProgress(
          phase: ExportPhase.done,
          autoJoinStage: WifiAutoJoinStage.attention,
        ),
        restoreUnconfirmed: false,
      );
      expect(withAttention.kind, withoutStage.kind);
      expect(withAttention.tone, withoutStage.tone);
      expect(
        identical(withAttention.errorToken, withoutStage.errorToken),
        isTrue,
      );
      expect(withAttention.resultPhase, withoutStage.resultPhase);
      expect(withAttention.networkStage, WifiAutoJoinStage.attention);
      expect(withoutStage.networkStage, isNull);
    }

    final integrityNoStage = summarizeWifiExportResult(
      verified: true,
      attemptedCount: 1,
      savedPaths: const <String>[],
      rejectedPaths: const <String>['i.opus'],
      outcomes: const <WifiExportFileOutcome>[outcome],
      progress: const ExportProgress(phase: ExportPhase.done),
      restoreUnconfirmed: false,
    );
    final integrityAttention = summarizeWifiExportResult(
      verified: true,
      attemptedCount: 1,
      savedPaths: const <String>[],
      rejectedPaths: const <String>['i.opus'],
      outcomes: const <WifiExportFileOutcome>[outcome],
      progress: const ExportProgress(
        phase: ExportPhase.done,
        autoJoinStage: WifiAutoJoinStage.attention,
      ),
      restoreUnconfirmed: false,
    );
    expect(
      identical(integrityNoStage.errorToken, M.exportIntegrityFailed),
      isTrue,
    );
    expect(
      identical(integrityAttention.errorToken, M.exportIntegrityFailed),
      isTrue,
    );
  });

  test('nextStep and retryable matrix', () {
    const integrity = WifiExportFileOutcome(
      fileName: 'i.opus',
      status: WifiExportFileStatus.integrityFailed,
    );
    const wav = WifiExportFileOutcome(
      fileName: 'w.opus',
      status: WifiExportFileStatus.wavConversionFailed,
    );
    const ownership = WifiExportFileOutcome(
      fileName: 'o.opus',
      status: WifiExportFileStatus.ownershipUnconfirmed,
    );
    const missing = WifiExportFileOutcome(
      fileName: 'm.opus',
      status: WifiExportFileStatus.missingOrUnusable,
    );

    WifiExportResultSummary build({
      required bool verified,
      required int attempted,
      required List<String> saved,
      required List<WifiExportFileOutcome> outcomes,
      ExportProgress progress = const ExportProgress(phase: ExportPhase.done),
    }) => summarizeWifiExportResult(
      verified: verified,
      attemptedCount: attempted,
      savedPaths: saved,
      rejectedPaths: <String>[for (final o in outcomes) o.fileName],
      outcomes: outcomes,
      progress: progress,
      restoreUnconfirmed: false,
    );

    final none = build(
      verified: false,
      attempted: 0,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[],
      progress: const ExportProgress(phase: ExportPhase.idle),
    );
    expect(none.nextStep, WifiExportNextStep.none);
    expect(none.retryable, isFalse);
    expect(none.detailText, isNull);

    final allSaved = build(
      verified: true,
      attempted: 1,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[],
    );
    expect(allSaved.nextStep, WifiExportNextStep.none);
    expect(allSaved.retryable, isFalse);
    expect(allSaved.detailText, isNull);

    final partialOwnership = build(
      verified: true,
      attempted: 2,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[ownership],
    );
    expect(partialOwnership.nextStep, WifiExportNextStep.checkLibrary);
    expect(partialOwnership.retryable, isFalse);
    expect(partialOwnership.detailText, isNull);

    final failedOwnership = build(
      verified: true,
      attempted: 1,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[ownership],
    );
    expect(failedOwnership.nextStep, WifiExportNextStep.checkLibrary);
    expect(failedOwnership.retryable, isFalse);

    final mixedOwnership = build(
      verified: true,
      attempted: 2,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[ownership, integrity],
    );
    expect(mixedOwnership.nextStep, WifiExportNextStep.checkLibrary);
    expect(mixedOwnership.retryable, isFalse);

    final wavPartial = build(
      verified: true,
      attempted: 1,
      saved: const <String>['/exports/w.opus'],
      outcomes: const <WifiExportFileOutcome>[wav],
    );
    expect(wavPartial.unsavedCount, 0);
    expect(wavPartial.nextStep, WifiExportNextStep.originalsKept);
    expect(wavPartial.retryable, isFalse);
    expect(wavPartial.detailText, isNull);

    final retryPartial = build(
      verified: true,
      attempted: 2,
      saved: const <String>['/exports/a.opus'],
      outcomes: const <WifiExportFileOutcome>[integrity],
    );
    expect(retryPartial.nextStep, WifiExportNextStep.retryExport);
    expect(retryPartial.retryable, isTrue);
    expect(
      retryPartial.detailText,
      isNull,
      reason: 'only a failed result with empty diagnostics carries detailText',
    );

    final failedDiagnostics = build(
      verified: true,
      attempted: 1,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[missing],
      progress: const ExportProgress(phase: ExportPhase.done, error: '内部错误'),
    );
    expect(failedDiagnostics.nextStep, WifiExportNextStep.retryExport);
    expect(failedDiagnostics.retryable, isTrue);
    expect(
      failedDiagnostics.detailText,
      isNull,
      reason: 'diagnostics are shown instead of progress.error',
    );

    const transferError = '网络中断。请保持设备靠近电脑后重新导出。';
    final failedEmpty = build(
      verified: false,
      attempted: 0,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[],
      progress: const ExportProgress(
        phase: ExportPhase.error,
        error: transferError,
      ),
    );
    expect(failedEmpty.diagnostics, isEmpty);
    expect(failedEmpty.nextStep, WifiExportNextStep.retryExport);
    expect(failedEmpty.retryable, isTrue);
    expect(failedEmpty.detailText, transferError);

    final failedEmptyNoError = build(
      verified: false,
      attempted: 0,
      saved: const <String>[],
      outcomes: const <WifiExportFileOutcome>[],
      progress: const ExportProgress(phase: ExportPhase.error),
    );
    expect(failedEmptyNoError.detailText, isNull);
  });

  test('unverifiedFailure builds the defensive failed summary', () {
    const transferError = '网络中断。请保持设备靠近电脑后重新导出。';
    final summary = WifiExportResultSummary.unverifiedFailure(
      progress: const ExportProgress(
        phase: ExportPhase.error,
        autoJoinStage: WifiAutoJoinStage.attention,
        error: transferError,
      ),
      restoreUnconfirmed: true,
      errorMessage: 'fallback message',
    );
    expect(summary.kind, WifiExportResultKind.failed);
    expect(summary.tone, WifiExportResultTone.error);
    expect(summary.savedCount, 0);
    expect(summary.unsavedCount, 0);
    expect(summary.attemptedCount, 0);
    expect(summary.diagnostics, isEmpty);
    expect(summary.counts, isEmpty);
    expect(summary.nextStep, WifiExportNextStep.retryExport);
    expect(summary.retryable, isTrue);
    expect(summary.networkStage, WifiAutoJoinStage.attention);
    expect(summary.restoreUnconfirmed, isTrue);
    expect(summary.detailText, transferError);
    expect(summary.errorToken, isNull);
    expect(summary.resultPhase, ExportPhase.done);

    final fallback = WifiExportResultSummary.unverifiedFailure(
      progress: const ExportProgress(
        phase: ExportPhase.error,
        autoJoinStage: WifiAutoJoinStage.starting,
      ),
      restoreUnconfirmed: false,
      errorMessage: 'fallback message',
    );
    expect(fallback.detailText, 'fallback message');
    expect(fallback.networkStage, isNull);
    expect(fallback.restoreUnconfirmed, isFalse);
    expect(fallback.errorToken, isNull);
    expect(fallback.resultPhase, ExportPhase.done);

    final bare = WifiExportResultSummary.unverifiedFailure(
      progress: const ExportProgress(
        phase: ExportPhase.error,
        autoJoinStage: WifiAutoJoinStage.left,
      ),
      restoreUnconfirmed: false,
      errorMessage: null,
    );
    expect(bare.detailText, isNull);
    expect(bare.networkStage, WifiAutoJoinStage.left);
    expect(bare.errorToken, isNull);
    expect(bare.resultPhase, ExportPhase.done);
  });

  test('new message tokens render in zh and en and include an action', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));

    expect(M.exportOwnershipUnconfirmed.key, 'errorExportOwnershipUnconfirmed');
    expect(M.exportOwnershipUnconfirmed.includesAction, isTrue);
    expect(
      M.exportOwnershipUnconfirmed.text(zh),
      zh.errorExportOwnershipUnconfirmed,
    );
    expect(
      M.exportOwnershipUnconfirmed.text(en),
      en.errorExportOwnershipUnconfirmed,
    );
    expect(M.exportOwnershipUnconfirmed.text(zh), '未能确认导出文件的归属，请先检查本地录音库。');
    expect(
      M.exportOwnershipUnconfirmed.text(en),
      'Could not confirm who owns the exported files. Check your local library first.',
    );

    expect(M.exportMissingOrUnusable.key, 'errorExportMissingOrUnusable');
    expect(M.exportMissingOrUnusable.includesAction, isTrue);
    expect(M.exportMissingOrUnusable.text(zh), zh.errorExportMissingOrUnusable);
    expect(M.exportMissingOrUnusable.text(en), en.errorExportMissingOrUnusable);
    expect(M.exportMissingOrUnusable.text(zh), '文件未能保存到本机，请重新导出。');
    expect(
      M.exportMissingOrUnusable.text(en),
      'Files could not be saved locally. Export again.',
    );
  });
}
