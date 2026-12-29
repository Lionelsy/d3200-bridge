import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../state/storage_summary.dart';
import '../../state/wav_cleanup.dart';
import '../../theme/app_tokens.dart';

/// Locally detected cleanup failure, kept as a semantic value instead of a
/// localized string so the sheet re-renders it in the current locale.
enum _LocalCleanupRefusal { failed, partialFailed }

/// Opened from the storage strip. Shows a dry-run first; deletion additionally
/// requires the second confirmation dialog.
Future<void> showWavCleanupSheet(
  BuildContext context,
  RecorderController controller,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    // The action row owns the exit; a swipe must not close a sheet whose
    // partial-failure result would then be lost (PopScope covers barrier and
    // system back, not drag-to-dismiss).
    enableDrag: false,
    backgroundColor: context.appColors.bgElevated,
    constraints: const BoxConstraints(maxWidth: AppLayout.contentMaxWidth),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(AppRadius.popover),
      ),
    ),
    builder: (_) => WavCleanupSheet(controller: controller),
  );
}

class WavCleanupSheet extends StatefulWidget {
  const WavCleanupSheet({super.key, required this.controller});

  final RecorderController controller;

  @override
  State<WavCleanupSheet> createState() => _WavCleanupSheetState();
}

class _WavCleanupSheetState extends State<WavCleanupSheet> {
  WavCleanupPlan? _plan;
  bool _loading = true;
  bool _running = false;
  bool _loadFailed = false;

  /// Last result of the separate stale-`.part` cleanup, shown inline because
  /// that action keeps the sheet open.
  WavCleanupOutcome? _partialOutcome;
  _LocalCleanupRefusal? _partialRefusal;

  /// Result of the last WAV-pair cleanup that kept the sheet open.
  ///
  /// A clean full success closes the sheet with a snackbar; anything else
  /// (every file refused, a partial failure, a refusal) stays here so every
  /// failure reason remains visible instead of disappearing with the sheet.
  WavCleanupOutcome? _lastOutcome;
  _LocalCleanupRefusal? _lastRefusal;

  /// Per-row cleanup selection. Empty on load: the sheet never preselects a
  /// WAV, because the device copy may already be gone and the local Opus may
  /// be the only remaining copy of the take.
  final Set<int> _selected = <int>{};

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load({bool keepSelection = false}) async {
    try {
      final plan = await widget.controller.prepareWavCleanup();
      if (!mounted) return;
      setState(() {
        _plan = plan;
        _loadFailed = false;
        if (!keepSelection) {
          _selected.clear();
        } else if (plan.blockedReason == null) {
          // A blocked plan carries no candidates (recording/export in use,
          // scan failure); intersecting with it would silently drop the
          // failed rows' ticks. Keep them until a real plan comes back — the
          // blocked plan cannot be executed, so stale ids are inert, and the
          // next successful load intersects with its fresh candidates.
          // The controller refuses a selection that is no longer a candidate,
          // so intersect with the fresh plan instead of re-sending stale ids.
          _selected.retainAll({
            for (final candidate in plan.candidates) candidate.fileId,
          });
        }
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadFailed = true;
        _loading = false;
      });
    }
  }

  List<WavCleanupCandidate> _selectedCandidates(WavCleanupPlan plan) => [
    for (final candidate in plan.candidates)
      if (_selected.contains(candidate.fileId)) candidate,
  ];

  Future<void> _confirmAndRun(WavCleanupPlan plan) async {
    // A failed rescan leaves the previous plan in `_plan`; the bottom action
    // is disabled in that state, and this guard is the second line of defence
    // so a stale plan can never drive another delete. The controller still
    // re-proves every candidate inside `executeWavCleanup`.
    if (_loadFailed || !identical(plan, _plan)) return;
    final selected = _selectedCandidates(plan);
    if (selected.isEmpty) return;
    final bytes = selected.fold<int>(
      0,
      (total, candidate) => total + candidate.wavBytes,
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final l = dialogContext.l10n;
        return AlertDialog(
          // A long, multi-sentence consent text must stay readable (short
          // window / large text scale) instead of clipping its last lines.
          scrollable: true,
          title: Text(l.wavCleanupDeleteDialogTitle),
          content: Text(
            l.wavCleanupDeleteDialogBody(
              selected.length,
              StorageSummary.formatBytes(bytes),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l.commonCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(
                l.wavCleanupConfirm,
                style: AppType.button.copyWith(color: context.appColors.coralText),
              ),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    // The sheet may have rescanned while the dialog was open (or a previous
    // load failed); never execute against a plan the inventory no longer
    // matches.
    if (_loadFailed || !identical(plan, _plan)) return;

    final messenger = ScaffoldMessenger.of(context);
    setState(() {
      _running = true;
      _lastOutcome = null;
      _lastRefusal = null;
    });
    try {
      final outcome = await widget.controller.executeWavCleanup(
        plan,
        selectedWavFileIds: Set<int>.of(_selected),
      );
      if (!mounted) return;
      if (outcome.deleted > 0 && outcome.failed.isEmpty) {
        setState(() => _running = false);
        Navigator.of(context).pop();
        messenger.showSnackBar(
          SnackBar(content: Text(_outcomeText(context.l10n, outcome))),
        );
        return;
      }
      // Anything short of a clean full success keeps the sheet open: the user
      // must see the first reason a file was kept, and the inventory is
      // rescanned so deleted rows and stale selections disappear.
      setState(() => _loading = true);
      await _load(keepSelection: true);
      if (!mounted) return;
      setState(() => _lastOutcome = outcome);
    } catch (error) {
      debugPrint('[WavCleanup] execute failed: $error');
      if (!mounted) return;
      setState(() {
        _lastOutcome = const WavCleanupOutcome();
        _lastRefusal = _LocalCleanupRefusal.failed;
      });
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  String _outcomeText(AppLocalizations l, WavCleanupOutcome outcome) {
    if (outcome.deleted == 0) {
      return outcome.refusedReason ?? l.wavCleanupNothingToClean;
    }
    final freed = StorageSummary.formatBytes(outcome.freedBytes);
    if (outcome.failed.isEmpty) {
      return l.wavCleanupOutcomeSuccess(outcome.deleted, freed);
    }
    return l.wavCleanupOutcomePartial(
      outcome.deleted,
      freed,
      outcome.failed.length,
    );
  }

  /// Headline for a cleanup that stayed in the sheet.
  String _runHeadline(AppLocalizations l, WavCleanupOutcome outcome) {
    if (outcome.deleted > 0) {
      return l.wavCleanupRunHeadlinePartial(
        outcome.deleted,
        StorageSummary.formatBytes(outcome.freedBytes),
        outcome.failed.length,
      );
    }
    return outcome.refusedReason ??
        switch (_lastRefusal) {
          _LocalCleanupRefusal.failed => l.wavCleanupFailed,
          _ => l.wavCleanupNothingCleaned,
        };
  }

  /// Second confirmation, then the controller's own stale-`.part` cleanup.
  ///
  /// The plan's count is only an estimate for the copy; the executor re-lists
  /// and re-checks every file, so the result (and
  /// `WavCleanupOutcome.refusedReason`) is what the sheet reports.
  Future<void> _confirmAndRunPartials(WavCleanupPlan plan) async {
    if (_loadFailed || !identical(plan, _plan)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final l = dialogContext.l10n;
        return AlertDialog(
          // The consent text can run several paragraphs at the 560 pt minimum
          // window or 2x text; keep the last sentences reachable by scrolling.
          scrollable: true,
          title: Text(l.wavCleanupPartialDialogTitle),
          content: Text(
            l.wavCleanupPartialDialogBody(
              plan.stalePartialCount,
              StorageSummary.formatBytes(plan.stalePartialBytes),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l.commonCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(
                l.wavCleanupConfirm,
                style: AppType.button.copyWith(color: context.appColors.coralText),
              ),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    if (_loadFailed || !identical(plan, _plan)) return;

    setState(() {
      _running = true;
      _partialOutcome = null;
      _partialRefusal = null;
    });
    try {
      final outcome = await widget.controller.executePartialCleanup();
      if (!mounted) return;
      // Deleted files changed the inventory: refresh the plan and stats, and
      // keep the user's WAV selection where it is still valid.
      await _load(keepSelection: true);
      if (!mounted) return;
      setState(() => _partialOutcome = outcome);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _partialOutcome = const WavCleanupOutcome();
        _partialRefusal = _LocalCleanupRefusal.partialFailed;
      });
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  String _partialHeadline(AppLocalizations l, WavCleanupOutcome outcome) {
    if (outcome.deleted > 0) {
      return l.wavCleanupPartialSuccess(
        outcome.deleted,
        StorageSummary.formatBytes(outcome.freedBytes),
      );
    }
    if (outcome.refusedReason != null) return outcome.refusedReason!;
    if (_partialRefusal == _LocalCleanupRefusal.partialFailed) {
      return l.wavCleanupPartialFailed;
    }
    return outcome.failed.isEmpty
        ? l.wavCleanupPartialEmpty
        : l.wavCleanupPartialNoneCleaned;
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final plan = _plan;
    final selectedCandidates = plan == null
        ? const <WavCleanupCandidate>[]
        : _selectedCandidates(plan);
    final selectedCount = selectedCandidates.length;
    final selectedBytes = selectedCandidates.fold<int>(
      0,
      (total, candidate) => total + candidate.wavBytes,
    );
    final canClean =
        !_loading &&
        !_running &&
        // A failed rescan keeps the old plan for display only; it must never
        // be offered for execution again.
        !_loadFailed &&
        plan != null &&
        plan.blockedReason == null &&
        selectedCount > 0;
    final canCleanPartials =
        !_loading &&
        !_running &&
        !_loadFailed &&
        plan != null &&
        plan.blockedReason == null &&
        plan.stalePartialCount > 0;
    final claimSkips = plan == null
        ? 0
        : plan.skips
              .where(
                (skip) =>
                    skip.reason == WavCleanupSkipReason.deviceDeleteClaimed,
              )
              .length;
    final otherSkips = plan == null ? 0 : plan.skips.length - claimSkips;
    return PopScope(
      // Block barrier taps and the system back gesture while a batch runs, so
      // the progress stays visible. Drag-to-dismiss is disabled on the route
      // itself (`enableDrag: false`), so this covers every exit.
      canPop: !_running,
      child: Padding(
        key: const ValueKey('wav-cleanup-sheet'),
        padding: EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.lg,
          AppSpacing.lg,
          AppSpacing.lg + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Only the inventory scrolls. 取消/清理 stay pinned at the bottom:
            // with many candidates or a short window they must not require
            // scrolling through the whole list first.
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(l.wavCleanupTitle, style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary)),
                    const SizedBox(height: AppSpacing.sm),
                    Text(l.wavCleanupIntro, style: AppType.secondary.copyWith(color: context.appColors.textSecondary)),
                    const SizedBox(height: AppSpacing.sm),
                    // The safety note is the one line the user must not miss;
                    // give it the warning fill instead of the smallest type.
                    Container(
                      key: const ValueKey('wav-cleanup-device-warning'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.sm,
                        vertical: AppSpacing.xs,
                      ),
                      decoration: BoxDecoration(
                        color: context.appColors.warningFill,
                        borderRadius: AppRadius.controlBorder,
                      ),
                      child: Text(
                        l.wavCleanupDeviceWarning,
                        style: AppType.secondary.copyWith(
                          color: context.appColors.warning,
                        ),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.md),
                    if (_loading)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.lg,
                        ),
                        child: Center(
                          child: TickerMode(
                            enabled: !MediaQuery.disableAnimationsOf(context),
                            child: const CircularProgressIndicator(),
                          ),
                        ),
                      )
                    else if (_loadFailed)
                      Column(
                        key: const ValueKey('wav-cleanup-load-error'),
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(l.wavCleanupLoadFailed, style: AppType.body.copyWith(color: context.appColors.textPrimary)),
                          const SizedBox(height: AppSpacing.xxs),
                          Text(
                            l.wavCleanupLoadErrorHint,
                            style: AppType.meta.copyWith(color: context.appColors.textMuted),
                          ),
                          const SizedBox(height: AppSpacing.sm),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: OutlinedButton(
                              key: const ValueKey('wav-cleanup-rescan'),
                              onPressed: _running
                                  ? null
                                  : () {
                                      setState(() => _loading = true);
                                      unawaited(_load(keepSelection: true));
                                    },
                              child: Text(l.wavCleanupRescan),
                            ),
                          ),
                        ],
                      )
                    else if (plan != null) ...[
                      Container(
                        key: const ValueKey('wav-cleanup-stats'),
                        padding: const EdgeInsets.all(AppSpacing.sm),
                        decoration: BoxDecoration(
                          color: context.appColors.surfaceAlt,
                          borderRadius: AppRadius.controlBorder,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: AppSpacing.xxs,
                          children: [
                            Text(
                              l.wavCleanupLocalWavStats(
                                plan.wavCount,
                                StorageSummary.formatBytes(plan.wavBytes),
                              ),
                              style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                            ),
                            Text(
                              l.wavCleanupOpusStats(
                                plan.opusCount,
                                StorageSummary.formatBytes(plan.opusBytes),
                              ),
                              style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                            ),
                            Text(
                              plan.partialWavCount == 0
                                  ? l.wavCleanupIncompleteOpusStatsWithTotal(
                                      plan.incompleteCount,
                                      StorageSummary.formatBytes(
                                        plan.incompleteBytes,
                                      ),
                                      StorageSummary.formatBytes(
                                        plan.trackedBytes,
                                      ),
                                    )
                                  : l.wavCleanupIncompleteOpusStats(
                                      plan.incompleteCount,
                                      StorageSummary.formatBytes(
                                        plan.incompleteBytes,
                                      ),
                                    ),
                              style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                            ),
                            if (plan.partialWavCount > 0) ...[
                              Text(
                                l.wavCleanupPartialWavStats(
                                  plan.partialWavCount,
                                  StorageSummary.formatBytes(
                                    plan.partialWavBytes,
                                  ),
                                ),
                                style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                              ),
                              Text(
                                l.wavCleanupTotalStats(
                                  StorageSummary.formatBytes(plan.trackedBytes),
                                ),
                                style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                              ),
                            ],
                            if (plan.rawOpusCount > 0)
                              Text(
                                l.wavCleanupRawOpusStats(
                                  plan.rawOpusCount,
                                  StorageSummary.formatBytes(plan.rawOpusBytes),
                                ),
                                style: AppType.meta.copyWith(color: context.appColors.textMuted),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      if (plan.blockedReason != null)
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              plan.blockedReason!,
                              key: const ValueKey('wav-cleanup-blocked'),
                              style: AppType.body.copyWith(
                                color: context.appColors.warning,
                              ),
                            ),
                            const SizedBox(height: AppSpacing.xs),
                            // A blocked plan is self-healing (recording/export
                            // finished, next scan succeeds). Without this button the
                            // sheet would have no way forward while the previous
                            // outcome stays visible.
                            Align(
                              alignment: Alignment.centerLeft,
                              child: OutlinedButton(
                                key: const ValueKey(
                                  'wav-cleanup-rescan-blocked',
                                ),
                                onPressed: _running
                                    ? null
                                    : () {
                                        setState(() => _loading = true);
                                        unawaited(_load(keepSelection: true));
                                      },
                                child: Text(l.wavCleanupRescan),
                              ),
                            ),
                          ],
                        )
                      else ...[
                        Text(
                          l.wavCleanupReclaimableSummary(
                            plan.reclaimableCount,
                            StorageSummary.formatBytes(plan.reclaimableBytes),
                          ),
                          key: const ValueKey('wav-cleanup-summary'),
                          style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        Text(
                          l.wavCleanupScanNote,
                          key: const ValueKey('wav-cleanup-scan-note'),
                          style: AppType.meta.copyWith(color: context.appColors.textMuted),
                        ),
                        if (plan.candidates.isNotEmpty) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Text(
                            l.wavCleanupSelectPrompt,
                            style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                          ),
                          const SizedBox(height: AppSpacing.sm),
                          Wrap(
                            key: const ValueKey('wav-cleanup-bulk-actions'),
                            spacing: AppSpacing.sm,
                            runSpacing: AppSpacing.xs,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              TextButton(
                                key: const ValueKey('wav-cleanup-select-all'),
                                onPressed: _running
                                    ? null
                                    : () => setState(() {
                                        _selected.addAll(
                                          plan.candidates.map(
                                            (candidate) => candidate.fileId,
                                          ),
                                        );
                                      }),
                                child: Text(l.librarySelectAll),
                              ),
                              TextButton(
                                key: const ValueKey(
                                  'wav-cleanup-clear-selection',
                                ),
                                onPressed: _running || selectedCount == 0
                                    ? null
                                    : () => setState(_selected.clear),
                                child: Text(l.libraryClearSelection),
                              ),
                              Text(
                                l.wavCleanupSelectedTotal(
                                  selectedCount,
                                  StorageSummary.formatBytes(selectedBytes),
                                ),
                                key: const ValueKey(
                                  'wav-cleanup-selected-total',
                                ),
                                style: AppType.meta.copyWith(color: context.appColors.textMuted),
                              ),
                            ],
                          ),
                          const SizedBox(height: AppSpacing.sm),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: AppSpacing.sm,
                            children: [
                              for (final candidate in plan.candidatesNewestFirst)
                                CheckboxListTile(
                                  key: ValueKey(
                                    'wav-cleanup-candidate-${candidate.fileId}',
                                  ),
                                  value: _selected.contains(candidate.fileId),
                                  onChanged: _running
                                      ? null
                                      : (checked) {
                                          setState(() {
                                            if (checked == true) {
                                              _selected.add(candidate.fileId);
                                            } else {
                                              _selected.remove(candidate.fileId);
                                            }
                                          });
                                        },
                                  contentPadding: EdgeInsets.zero,
                                  controlAffinity:
                                      ListTileControlAffinity.leading,
                                  title: Tooltip(
                                    message: _fileName(candidate),
                                    excludeFromSemantics: true,
                                    child: Text(
                                      _fileName(candidate),
                                      style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  subtitle: Tooltip(
                                    message: _candidateSubtitle(l, candidate),
                                    excludeFromSemantics: true,
                                    child: Text(
                                      _candidateSubtitle(l, candidate),
                                      style: AppType.meta.copyWith(color: context.appColors.textMuted),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ] else ...[
                          const SizedBox(height: AppSpacing.sm),
                          Text(
                            plan.wavCount == 0
                                ? l.wavCleanupNoWav
                                : l.wavCleanupNothingCleanable,
                            key: const ValueKey('wav-cleanup-empty'),
                            style: AppType.meta.copyWith(color: context.appColors.textMuted),
                          ),
                        ],
                        if (claimSkips > 0) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Text(
                            l.wavCleanupClaimSkips(claimSkips),
                            key: const ValueKey('wav-cleanup-claims'),
                            style: AppType.meta.copyWith(color: context.appColors.textMuted),
                          ),
                        ],
                        if (otherSkips > 0) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Text(
                            l.wavCleanupOtherSkips(otherSkips),
                            style: AppType.meta.copyWith(color: context.appColors.textMuted),
                          ),
                        ],
                      ],
                      if (plan.stalePartialCount > 0) ...[
                        const SizedBox(height: AppSpacing.md),
                        Text(
                          l.wavCleanupStalePartialsStats(
                            plan.stalePartialCount,
                            StorageSummary.formatBytes(plan.stalePartialBytes),
                          ),
                          key: const ValueKey('wav-cleanup-partials-stats'),
                          style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        OutlinedButton(
                          key: const ValueKey('wav-cleanup-partials'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: context.appColors.coralText,
                          ),
                          onPressed: canCleanPartials
                              ? () => _confirmAndRunPartials(plan)
                              : null,
                          child: Text(l.wavCleanupPartialsButton),
                        ),
                      ],
                    ],
                    // Results stay outside the plan branch: a failed rescan hides
                    // the plan (and disables its actions), but the user must still
                    // see what the last run did and why files were kept. The failed
                    // list is bounded so a long batch cannot push the buttons
                    // off-screen.
                    if (_lastOutcome != null) ...[
                      const SizedBox(height: AppSpacing.md),
                      Text(
                        _runHeadline(l, _lastOutcome!),
                        key: const ValueKey('wav-cleanup-run-result'),
                        style: AppType.body.copyWith(color: context.appColors.textPrimary),
                      ),
                      if (_lastOutcome!.failed.isNotEmpty)
                        ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxHeight: AppLayout.resultScrollMaxHeight,
                          ),
                          child: SingleChildScrollView(
                            key: const ValueKey('wav-cleanup-run-failed'),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (
                                  var i = 0;
                                  i < _lastOutcome!.failed.length;
                                  i++
                                )
                                  Text(
                                    _lastOutcome!.failed[i],
                                    key: ValueKey('wav-cleanup-run-failed-$i'),
                                    style: AppType.meta.copyWith(
                                      color: context.appColors.warning,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                    ],
                    // The partial-cleanup result stays visible after the refresh
                    // even when the cleanup removed every stale partial (the entry
                    // above then disappears), and across a failed rescan.
                    if (_partialOutcome != null) ...[
                      const SizedBox(height: AppSpacing.sm),
                      Text(
                        _partialHeadline(l, _partialOutcome!),
                        key: const ValueKey('wav-cleanup-partial-result'),
                        style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                      ),
                      if (_partialOutcome!.failed.isNotEmpty)
                        Text(
                          l.wavCleanupPartialFailedCount(
                            _partialOutcome!.failed.length,
                          ),
                          key: const ValueKey('wav-cleanup-partial-failed'),
                          style: AppType.meta.copyWith(color: context.appColors.textMuted),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            if (_running) ...[
              TickerMode(
                enabled: !MediaQuery.disableAnimationsOf(context),
                child: const LinearProgressIndicator(),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(l.wavCleanupRunning, style: AppType.secondary.copyWith(color: context.appColors.textSecondary)),
              const SizedBox(height: AppSpacing.sm),
            ],
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  key: const ValueKey('wav-cleanup-cancel'),
                  onPressed: _running
                      ? null
                      : () => Navigator.of(context).pop(),
                  child: Text(l.commonCancel),
                ),
                const SizedBox(width: AppSpacing.sm),
                FilledButton(
                  key: const ValueKey('wav-cleanup-confirm'),
                  onPressed: canClean ? () => _confirmAndRun(plan) : null,
                  child: Text(l.wavCleanupConfirm),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Date, duration and size for one candidate row.
  ///
  /// Everything is derived from the plan (timestamp-shaped file id + proven WAV
  /// size), so rendering a long list never touches the filesystem.
  static String _candidateSubtitle(
    AppLocalizations l,
    WavCleanupCandidate candidate,
  ) {
    final recordedAt = candidate.recordedAt;
    final date = recordedAt == null
        ? l.wavCleanupDateUnknown
        : '${recordedAt.year}-${_two(recordedAt.month)}-'
              '${_two(recordedAt.day)} ${_two(recordedAt.hour)}:'
              '${_two(recordedAt.minute)}';
    return '$date · ${_durationText(candidate.audioDuration)} · '
        '${StorageSummary.formatBytes(candidate.wavBytes)}';
  }

  static String _durationText(Duration duration) {
    final seconds = duration.inSeconds;
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final remainingSeconds = seconds % 60;
    final minuteText = _two(minutes);
    final secondText = _two(remainingSeconds);
    return hours > 0
        ? '$hours:$minuteText:$secondText'
        : '$minuteText:$secondText';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');

  static String _fileName(WavCleanupCandidate candidate) {
    if (candidate.label.isNotEmpty) return candidate.label;
    final parts = candidate.wavPath.split('/');
    return parts.isEmpty ? candidate.wavPath : parts.last;
  }
}
