import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../state/recorder_controller.dart';
import '../../state/storage_summary.dart';
import '../../state/wav_cleanup.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';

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
    backgroundColor: AppColors.bgElevated,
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
  String? _loadError;

  /// Last result of the separate stale-`.part` cleanup, shown inline because
  /// that action keeps the sheet open.
  WavCleanupOutcome? _partialOutcome;

  /// Result of the last WAV-pair cleanup that kept the sheet open.
  ///
  /// A clean full success closes the sheet with a snackbar; anything else
  /// (every file refused, a partial failure, a refusal) stays here so every
  /// failure reason remains visible instead of disappearing with the sheet.
  WavCleanupOutcome? _lastOutcome;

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
        _loadError = null;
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
        _loadError = '无法统计 WAV，请稍后重试';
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
    if (_loadError != null || !identical(plan, _plan)) return;
    final selected = _selectedCandidates(plan);
    if (selected.isEmpty) return;
    final bytes = selected.fold<int>(
      0,
      (total, candidate) => total + candidate.wavBytes,
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        // A long, multi-sentence consent text must stay readable (short
        // window / large text scale) instead of clipping its last lines.
        scrollable: true,
        title: const Text('删除这些 WAV？'),
        content: Text(
          '将永久删除选中的 ${selected.length} 个 WAV'
          '（约 ${StorageSummary.formatBytes(bytes)}），'
          '保留对应的 Opus 原始录音、转写、说话人姓名和翻译。'
          '之后播放会按需生成 Ogg，App 不会再自动为它生成 WAV'
          '（Opus 之后被替换时除外）。'
          'Opus 仅校验了大小与帧对齐，未验证能否解码；'
          '若 Opus 损坏，播放可能失败。'
          '此操作无法撤销。\n\n'
          '设备副本可能已被自动删除，本机 Opus 可能是唯一副本。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清理', style: TextStyle(color: AppColors.coral)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // The sheet may have rescanned while the dialog was open (or a previous
    // load failed); never execute against a plan the inventory no longer
    // matches.
    if (_loadError != null || !identical(plan, _plan)) return;

    final messenger = ScaffoldMessenger.of(context);
    setState(() {
      _running = true;
      _lastOutcome = null;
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
        messenger.showSnackBar(SnackBar(content: Text(_outcomeText(outcome))));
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
      setState(
        () =>
            _lastOutcome = const WavCleanupOutcome(refusedReason: '清理失败，请稍后重试'),
      );
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  String _outcomeText(WavCleanupOutcome outcome) {
    if (outcome.deleted == 0) {
      return outcome.refusedReason ?? '没有可清理的 WAV';
    }
    final freed = StorageSummary.formatBytes(outcome.freedBytes);
    if (outcome.failed.isEmpty) {
      return '已清理 ${outcome.deleted} 个 WAV，释放 $freed';
    }
    return '已清理 ${outcome.deleted} 个 WAV，释放 $freed，'
        '${outcome.failed.length} 个已保留';
  }

  /// Headline for a cleanup that stayed in the sheet.
  String _runHeadline(WavCleanupOutcome outcome) {
    if (outcome.deleted > 0) {
      return '已清理 ${outcome.deleted} 个 WAV，释放 '
          '${StorageSummary.formatBytes(outcome.freedBytes)}；'
          '${outcome.failed.length} 个已保留。';
    }
    return outcome.refusedReason ?? '没有清理任何 WAV。';
  }

  /// Second confirmation, then the controller's own stale-`.part` cleanup.
  ///
  /// The plan's count is only an estimate for the copy; the executor re-lists
  /// and re-checks every file, so the result (and
  /// `WavCleanupOutcome.refusedReason`) is what the sheet reports.
  Future<void> _confirmAndRunPartials(WavCleanupPlan plan) async {
    if (_loadError != null || !identical(plan, _plan)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        // The consent text can run several paragraphs at the 560 pt minimum
        // window or 2x text; keep the last sentences reachable by scrolling.
        scrollable: true,
        title: const Text('清理未完成文件？'),
        content: Text(
          '将永久删除闲置超过 10 分钟的 .wav.part / .opus.part 临时文件'
          '（当前约 ${plan.stalePartialCount} 个，'
          '${StorageSummary.formatBytes(plan.stalePartialBytes)}）。\n\n'
          '不会删除 .opus.incomplete，也不会删除最终的 .wav / .opus / '
          '.opus.bin、转写、说话人姓名或设备端录音。实际清理数量以执行结果为准。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清理', style: TextStyle(color: AppColors.coral)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (_loadError != null || !identical(plan, _plan)) return;

    setState(() {
      _running = true;
      _partialOutcome = null;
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
      setState(
        () => _partialOutcome = const WavCleanupOutcome(
          refusedReason: '无法清理未完成文件，请稍后重试',
        ),
      );
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  String _partialHeadline(WavCleanupOutcome outcome) {
    if (outcome.deleted > 0) {
      return '已清理 ${outcome.deleted} 个，释放 '
          '${StorageSummary.formatBytes(outcome.freedBytes)}';
    }
    if (outcome.refusedReason != null) return outcome.refusedReason!;
    return outcome.failed.isEmpty ? '没有可清理的未完成文件' : '未清理任何未完成文件';
  }

  @override
  Widget build(BuildContext context) {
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
        _loadError == null &&
        plan != null &&
        plan.blockedReason == null &&
        selectedCount > 0;
    final canCleanPartials =
        !_loading &&
        !_running &&
        _loadError == null &&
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
                    Text('清理 WAV 副本', style: AppType.sectionTitle),
                    const SizedBox(height: AppSpacing.sm),
                    Text(
                      '同时存在 WAV 与其原始 Opus 时，可以删除体积更大的 WAV。'
                      'Opus、转写和翻译会保留；只有唯一 Opus 且 WAV 头/大小完全匹配的录音才会列出。',
                      style: AppType.secondary,
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    // The safety note is the one line the user must not miss;
                    // give it the warning fill instead of the smallest type.
                    Container(
                      key: const ValueKey('wav-cleanup-device-warning'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.sm,
                        vertical: AppSpacing.xs,
                      ),
                      decoration: const BoxDecoration(
                        color: AppColors.warningFill,
                        borderRadius: AppRadius.controlBorder,
                      ),
                      child: Text(
                        '设备副本可能已被自动删除，本机 Opus 可能是唯一副本。',
                        style: AppType.secondary.copyWith(
                          color: AppColors.warning,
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
                    else if (_loadError != null)
                      Column(
                        key: const ValueKey('wav-cleanup-load-error'),
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(_loadError!, style: AppType.body),
                          const SizedBox(height: AppSpacing.xxs),
                          Text(
                            '本地目录暂时不可用；上次清理结果（如有）仍保留，重新扫描后再试。',
                            style: AppType.meta,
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
                              child: const Text('重新扫描'),
                            ),
                          ),
                        ],
                      )
                    else if (plan != null) ...[
                      Container(
                        key: const ValueKey('wav-cleanup-stats'),
                        padding: const EdgeInsets.all(AppSpacing.sm),
                        decoration: const BoxDecoration(
                          color: AppColors.surfaceAlt,
                          borderRadius: AppRadius.controlBorder,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: AppSpacing.xxs,
                          children: [
                            Text(
                              '本地 WAV ${plan.wavCount} 个 · '
                              '${StorageSummary.formatBytes(plan.wavBytes)}',
                              style: AppType.secondary,
                            ),
                            Text(
                              'Opus ${plan.opusCount} 个 · '
                              '${StorageSummary.formatBytes(plan.opusBytes)}',
                              style: AppType.secondary,
                            ),
                            Text(
                              '未完成 .opus.incomplete ${plan.incompleteCount} 个 · '
                              '${StorageSummary.formatBytes(plan.incompleteBytes)}'
                              '${plan.partialWavCount == 0 ? ' · 合计 ${StorageSummary.formatBytes(plan.trackedBytes)}' : ''}',
                              style: AppType.secondary,
                            ),
                            if (plan.partialWavCount > 0) ...[
                              Text(
                                '未完成 .wav.part ${plan.partialWavCount} 个 · '
                                '${StorageSummary.formatBytes(plan.partialWavBytes)}',
                                style: AppType.secondary,
                              ),
                              Text(
                                '合计 ${StorageSummary.formatBytes(plan.trackedBytes)}',
                                style: AppType.secondary,
                              ),
                            ],
                            if (plan.rawOpusCount > 0)
                              Text(
                                '加密原始文件 .opus.bin ${plan.rawOpusCount} 个 · '
                                '${StorageSummary.formatBytes(plan.rawOpusBytes)}'
                                '（不计入合计）',
                                style: AppType.meta,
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
                                color: AppColors.warning,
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
                                child: const Text('重新扫描'),
                              ),
                            ),
                          ],
                        )
                      else ...[
                        Text(
                          '可清理 ${plan.reclaimableCount} 个 · 约 '
                          '${StorageSummary.formatBytes(plan.reclaimableBytes)}',
                          key: const ValueKey('wav-cleanup-summary'),
                          style: AppType.rowTitle,
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        Text(
                          '扫描结果；执行时会重新校验每个文件，不匹配的会保留。',
                          key: const ValueKey('wav-cleanup-scan-note'),
                          style: AppType.meta,
                        ),
                        if (plan.candidates.isNotEmpty) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Text('勾选要清理的 WAV（默认不选）：', style: AppType.secondary),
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
                                child: const Text('全选'),
                              ),
                              TextButton(
                                key: const ValueKey(
                                  'wav-cleanup-clear-selection',
                                ),
                                onPressed: _running || selectedCount == 0
                                    ? null
                                    : () => setState(_selected.clear),
                                child: const Text('清空'),
                              ),
                              Text(
                                '已选 $selectedCount 个 · 约 '
                                '${StorageSummary.formatBytes(selectedBytes)}',
                                key: const ValueKey(
                                  'wav-cleanup-selected-total',
                                ),
                                style: AppType.meta,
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
                                      style: AppType.secondary,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  subtitle: Tooltip(
                                    message: _candidateSubtitle(candidate),
                                    excludeFromSemantics: true,
                                    child: Text(
                                      _candidateSubtitle(candidate),
                                      style: AppType.meta,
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
                                ? '本地没有 WAV 副本。'
                                : '没有可清理的 WAV。只有同时存在唯一 Opus、'
                                      'WAV 头/大小匹配且未被录音或播放占用的录音才会列出；'
                                      '下方是跳过原因统计。',
                            key: const ValueKey('wav-cleanup-empty'),
                            style: AppType.meta,
                          ),
                        ],
                        if (claimSkips > 0) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Text(
                            '$claimSkips 个 WAV 的设备端删除待确认，暂不清理。',
                            key: const ValueKey('wav-cleanup-claims'),
                            style: AppType.meta,
                          ),
                        ],
                        if (otherSkips > 0) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Text(
                            '$otherSkips 个 WAV 暂不清理（缺少唯一 Opus，'
                            '或大小/头/时间不匹配）。',
                            style: AppType.meta,
                          ),
                        ],
                      ],
                      if (plan.stalePartialCount > 0) ...[
                        const SizedBox(height: AppSpacing.md),
                        Text(
                          '未完成的 .wav.part / .opus.part ${plan.stalePartialCount} 个 · '
                          '${StorageSummary.formatBytes(plan.stalePartialBytes)}'
                          '（闲置超过 10 分钟）',
                          key: const ValueKey('wav-cleanup-partials-stats'),
                          style: AppType.secondary,
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        OutlinedButton(
                          key: const ValueKey('wav-cleanup-partials'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.coral,
                          ),
                          onPressed: canCleanPartials
                              ? () => _confirmAndRunPartials(plan)
                              : null,
                          child: const Text('清理未完成文件（.part）'),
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
                        _runHeadline(_lastOutcome!),
                        key: const ValueKey('wav-cleanup-run-result'),
                        style: AppType.body,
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
                                      color: AppColors.warning,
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
                        _partialHeadline(_partialOutcome!),
                        key: const ValueKey('wav-cleanup-partial-result'),
                        style: AppType.secondary,
                      ),
                      if (_partialOutcome!.failed.isNotEmpty)
                        Text(
                          '${_partialOutcome!.failed.length} 个文件未能删除',
                          key: const ValueKey('wav-cleanup-partial-failed'),
                          style: AppType.meta,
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
              Text('正在清理，请勿退出…', style: AppType.secondary),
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
                  child: const Text('取消'),
                ),
                const SizedBox(width: AppSpacing.sm),
                FilledButton(
                  key: const ValueKey('wav-cleanup-confirm'),
                  onPressed: canClean ? () => _confirmAndRun(plan) : null,
                  child: const Text('清理'),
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
  static String _candidateSubtitle(WavCleanupCandidate candidate) {
    final recordedAt = candidate.recordedAt;
    final date = recordedAt == null
        ? '日期未知'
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
