part of '../files_screen.dart';

/// Full text for the header error card. The card itself is capped at three
/// lines so a long backend message cannot push the library out of view; this
/// dialog keeps the complete message scrollable.
Future<void> _showFilesErrorDetails(BuildContext context, String message) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      scrollable: true,
      title: const Text('错误详情'),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.4,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('files-error-details-scroll'),
          child: SelectableText(
            message,
            key: const ValueKey('files-error-details'),
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

class _ExportBanner extends StatelessWidget {
  const _ExportBanner({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = c.exportProgress;
    if (p.phase == ExportPhase.idle) return const SizedBox.shrink();

    Color color;
    IconData icon;
    switch (p.phase) {
      case ExportPhase.error:
        color = AppColors.coral;
        icon = Icons.error_outline_rounded;
      case ExportPhase.done:
        color = AppColors.mint;
        icon = Icons.check_circle_outline_rounded;
      case ExportPhase.awaitJoin:
        color = AppColors.amber;
        icon = Icons.wifi_rounded;
      default:
        color = AppColors.accent;
        icon = Icons.cloud_download_rounded;
    }

    // The Wi‑Fi service emits `done` with raw `savedPaths` before the
    // controller has converted and byte-verified them. Never render that raw
    // list as saved: until verification finishes show a neutral checking line,
    // afterwards trust only `wifiExportSavedPaths`.
    final verifying = p.phase == ExportPhase.done && !c.wifiExportVerified;
    final savedPaths = c.wifiExportVerified
        ? c.wifiExportSavedPaths
        : const <String>[];
    final savedNames = savedPaths
        .take(3)
        .map((e) => e.split('/').last)
        .join(', ');
    final savedText =
        '已保存到应用 Documents/AnkerRecorder/exports\n'
        '$savedNames${savedPaths.length > 3 ? ' 等 ${savedPaths.length} 个' : ''}';
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final progressValue = p.phase == ExportPhase.transferring
        ? p.batchFraction
        : null;

    return SurfaceCard(
      key: const ValueKey('files-export-banner'),
      borderColor: color.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  verifying
                      ? '正在校验文件完整性…'
                      // An all-rejected transfer sets phase=error while the
                      // controller's message still says 「导出完成但没有完整
                      // 文件」. Never echo a completion word for a failed
                      // transfer; the error line below carries the detail.
                      : p.phase == ExportPhase.error
                      ? '导出未完成'
                      : p.message.isNotEmpty
                      ? p.message
                      : p.phase.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
              if (p.phase == ExportPhase.done || p.phase == ExportPhase.error)
                IconButton(
                  tooltip: '关闭',
                  onPressed: c.clearExportState,
                  icon: const Icon(Icons.close, size: 18),
                  color: AppColors.textMuted,
                )
              else if (p.phase != ExportPhase.idle)
                TextButton(
                  onPressed: c.cancelWifiExport,
                  child: const Text('取消'),
                ),
            ],
          ),
          if (p.phase == ExportPhase.transferring ||
              p.phase == ExportPhase.connectingWs) ...[
            const SizedBox(height: 10),
            if (!reduceMotion || progressValue != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: progressValue,
                  minHeight: 6,
                  backgroundColor: AppColors.border,
                  color: color,
                ),
              ),
            const SizedBox(height: 6),
            Text(
              p.totalFiles > 0
                  ? '文件 ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.phase == ExportPhase.transferring && p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                        '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}'
                  : '',
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 11,
              ),
            ),
          ],
          if (savedPaths.isNotEmpty) ...[
            const SizedBox(height: 8),
            Tooltip(
              message: savedText,
              excludeFromSemantics: true,
              child: Text(
                savedText,
                key: const ValueKey('files-export-saved-paths'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 11,
                ),
              ),
            ),
          ],
          if (p.error != null) ...[
            const SizedBox(height: 6),
            Tooltip(
              message: p.error!,
              excludeFromSemantics: true,
              child: Text(
                p.error!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: AppColors.coral, fontSize: 12),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

const _pendingBannerKey = ValueKey('files-pending-export-banner');
const _pendingContinueKey = ValueKey('files-pending-export-continue');
const _pendingDiscardKey = ValueKey('files-pending-export-discard');
const _pendingCancelKey = ValueKey('files-pending-export-cancel');
const _pendingBlockedKey = ValueKey('files-pending-export-blocked');
const _pendingErrorKey = ValueKey('files-pending-export-error');
const _pendingVerifyingKey = ValueKey('files-pending-export-verifying');
const _pendingStatusKey = ValueKey('files-pending-export-status');

const _pendingContinueFailedMessage = '未能开始继续导出：请确认设备已连接，且当前没有录音或传输。';
const _pendingManualContinueFailedMessage = '未能开始继续导出：请确认已加入设备热点后重试。';
const _pendingDiscardFailedMessage = '未能丢弃续传计划，请稍后重试。';

const _pendingAutoStartingMessage = '设备热点启动中…';
const _pendingAutoJoiningPrefix = '正在自动连接设备热点';
const _pendingAutoConnectedPrefix = '已连接设备热点';

bool _isAutoJoinProgress(ExportProgress p) =>
    p.phase == ExportPhase.awaitJoin &&
    (p.message == _pendingAutoStartingMessage ||
        p.message.startsWith(_pendingAutoJoiningPrefix) ||
        p.message.startsWith(_pendingAutoConnectedPrefix));

String? _continueBlockedReason(RecorderController c, ExportProgress p) {
  if (p.phase == ExportPhase.done && !c.wifiExportVerified) {
    return '正在校验文件完整性…';
  }
  if (!c.connected) return '请先连接设备后再继续导出';
  if (c.deviceTakeMayBeOpen) return '录音状态待确认，请先结束录音';
  if (c.recording ||
      c.recordingPaused ||
      c.realtimeState.active ||
      c.fileProcessingBusy) {
    return '录音保存完成后再继续导出';
  }
  if (c.bleBatchDownloadActive ||
      c.downloadingFileId != null ||
      c.autoTransferActive) {
    return '当前传输结束后再继续导出';
  }
  if (c.isWifiExportSession || c.isExporting) return '当前导出结束后再继续';
  if (c.phase == AppPhase.busy) return '设备忙碌中，请稍后再继续导出';
  return null;
}

/// Keyed message slot so finders and accessibility can target the wrapper
/// while the visible line stays a plain [Text].
Widget _pendingMessage(Key key, String text, {TextStyle? style}) {
  return Column(
    key: key,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [Text(text, style: style)],
  );
}

/// Resume entry for a previously interrupted batch export.
///
/// The banner stays local to the library header: it reads the controller's
/// pending flag and progress through the parent rebuild and never adds its
/// own timers, streams or listeners. Every visible state keeps at least one
/// working exit (continue / discard / cancel).
class _PendingExportBanner extends StatefulWidget {
  const _PendingExportBanner({required this.controller});

  final RecorderController controller;

  @override
  State<_PendingExportBanner> createState() => _PendingExportBannerState();
}

class _PendingExportBannerState extends State<_PendingExportBanner> {
  Future<void>? _pendingContinueFuture;
  Future<void>? _manualContinueFuture;
  bool _continueWasAccepted = false;
  ExportProgress? _continueBaselineProgress;
  AppPhase? _continueBaselinePhase;
  bool _discarding = false;
  bool _cancelling = false;
  String? _actionError;

  @override
  void didUpdateWidget(covariant _PendingExportBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    final c = widget.controller;
    if (_pendingContinueFuture == null) {
      // An accepted pending continue may only keep the stale manual-wait
      // fallback while its own auto-join progress still stands. Any other
      // progress (for example a brand-new export starting with openingSoftAp
      // and entering the same auto hotspot wait) owns a fresh run and must
      // not inherit that acceptance.
      if (!_isAutoJoinProgress(c.exportProgress)) {
        _continueWasAccepted = false;
      }
    } else if (!_continueWasAccepted) {
      if (!identical(c.exportProgress, _continueBaselineProgress) ||
          c.phase != _continueBaselinePhase) {
        _continueWasAccepted = true;
      }
    }
  }

  void _startContinue() {
    final c = widget.controller;
    if (_pendingContinueFuture != null || _discarding || _cancelling) return;
    setState(() => _actionError = null);
    final baselineProgress = c.exportProgress;
    final baselinePhase = c.phase;
    _continueBaselineProgress = baselineProgress;
    _continueBaselinePhase = baselinePhase;
    _continueWasAccepted = false;
    var failed = false;
    Future<void> raw;
    try {
      raw = c.continuePendingWifiExport();
    } catch (_) {
      failed = true;
      raw = Future<void>.value();
    }
    final completion = raw.then<void>(
      (_) {},
      onError: (Object _) {
        failed = true;
      },
    );
    late final Future<void> tracked;
    tracked = completion.whenComplete(() {
      if (!identical(_pendingContinueFuture, tracked)) return;
      final finalChanged =
          !identical(c.exportProgress, baselineProgress) ||
          c.phase != baselinePhase;
      final accepted = _continueWasAccepted || finalChanged;
      if (!mounted) return;
      setState(() {
        _pendingContinueFuture = null;
        if (finalChanged) _continueWasAccepted = true;
        if (failed ||
            (!accepted &&
                c.hasPendingWifiExport &&
                !c.isWifiExportSession &&
                !c.isExporting)) {
          _actionError = _pendingContinueFailedMessage;
        }
      });
    });
    setState(() {
      _pendingContinueFuture = tracked;
    });
  }

  void _startManualContinue() {
    final c = widget.controller;
    if (_manualContinueFuture != null || _discarding || _cancelling) return;
    setState(() => _actionError = null);
    final baselineProgress = c.exportProgress;
    final baselinePhase = c.phase;
    var failed = false;
    Future<void> raw;
    try {
      raw = c.continueWifiExport().then<void>((_) {});
    } catch (_) {
      failed = true;
      raw = Future<void>.value();
    }
    final completion = raw.then<void>(
      (_) {},
      onError: (Object _) {
        failed = true;
      },
    );
    late final Future<void> tracked;
    tracked = completion.whenComplete(() {
      if (!identical(_manualContinueFuture, tracked)) return;
      final finalChanged =
          !identical(c.exportProgress, baselineProgress) ||
          c.phase != baselinePhase;
      if (!mounted) return;
      setState(() {
        _manualContinueFuture = null;
        if (failed || !finalChanged) {
          _actionError = _pendingManualContinueFailedMessage;
        }
      });
    });
    setState(() {
      _manualContinueFuture = tracked;
    });
  }

  Future<void> _cancelBusy() async {
    if (_cancelling || _discarding) return;
    final c = widget.controller;
    setState(() {
      _cancelling = true;
      _actionError = null;
    });
    try {
      await c.cancelWifiExport();
    } catch (e) {
      if (mounted) setState(() => _actionError = '取消导出失败：$e');
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  Future<void> _discardPending() async {
    if (_discarding || _cancelling) return;
    final c = widget.controller;
    setState(() {
      _discarding = true;
      _actionError = null;
    });
    final pendingFuture = _pendingContinueFuture;
    final manualFuture = _manualContinueFuture;
    final hadLiveSession = c.isWifiExportSession || c.isExporting;
    final active =
        pendingFuture != null || manualFuture != null || hadLiveSession;
    if (active) {
      try {
        await c.cancelWifiExport();
      } catch (_) {}
    }
    // A pending continue that has not published an export session yet (for
    // example, it is still awaiting the encryption handshake) has nothing
    // live to drain once cancelWifiExport invalidated its run. Waiting for
    // its future here would hold discard behind that handshake timeout and
    // leave the banner without a usable exit.
    final drainPendingContinue =
        pendingFuture != null && (hadLiveSession || manualFuture != null);
    final futuresToDrain = <Future<void>>[
      if (drainPendingContinue) pendingFuture,
      ?manualFuture,
    ];
    for (final future in futuresToDrain) {
      try {
        await future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (drainPendingContinue &&
        identical(_pendingContinueFuture, pendingFuture) &&
        (c.isWifiExportSession || c.isExporting || c.phase == AppPhase.busy)) {
      try {
        await c.cancelWifiExport();
        await pendingFuture.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    for (var i = 0; i < 4; i++) {
      if (!c.isWifiExportSession && !c.isExporting) break;
      await Future<void>.microtask(() {});
    }
    Object? lastError;
    Future<bool> attempt() async {
      try {
        await c.discardPendingWifiExport();
      } catch (e) {
        lastError = e;
      }
      return !c.hasPendingWifiExport;
    }

    var cleared = await attempt();
    if (!cleared) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      cleared = await attempt();
    }
    if (!mounted) return;
    setState(() {
      _discarding = false;
      if (!cleared) {
        _actionError = lastError == null
            ? _pendingDiscardFailedMessage
            : '未能丢弃续传计划：$lastError';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final p = c.exportProgress;
    final hasFuture =
        _pendingContinueFuture != null || _manualContinueFuture != null;
    final busyTransfer = c.isExporting;
    final autoJoinActive = _isAutoJoinProgress(p);
    final staleAuto = autoJoinActive && _continueWasAccepted && !hasFuture;
    final autoBusy = autoJoinActive && !staleAuto;
    final manualWait =
        !busyTransfer &&
        !autoBusy &&
        p.phase == ExportPhase.awaitJoin &&
        p.endpoint != null;
    final verifying =
        !busyTransfer &&
        !autoBusy &&
        hasFuture &&
        p.phase == ExportPhase.done &&
        !c.wifiExportVerified;
    final manualBusy =
        !busyTransfer &&
        !autoBusy &&
        !verifying &&
        _manualContinueFuture != null;
    final preparing =
        !busyTransfer &&
        !autoBusy &&
        !manualWait &&
        !verifying &&
        !manualBusy &&
        hasFuture;
    final activeJobs =
        busyTransfer || autoBusy || manualBusy || verifying || preparing;
    final actionsLocked = _discarding || _cancelling;
    final showCancel = activeJobs ? !preparing : hasFuture;
    final blockedReason = hasFuture
        ? '正在继续导出…'
        : _continueBlockedReason(c, p);
    final errorText = _actionError ?? p.error;

    final bool continueEnabled;
    if (activeJobs) {
      continueEnabled = false;
    } else if (manualWait) {
      continueEnabled = _manualContinueFuture == null && !actionsLocked;
    } else {
      continueEnabled = blockedReason == null && !hasFuture && !actionsLocked;
    }
    final continueTooltip = !activeJobs && !manualWait && blockedReason != null
        ? blockedReason
        : null;

    final children = <Widget>[
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.sync_problem_rounded, color: AppColors.amber, size: 20),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              '上次导出未完成',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.rowTitle,
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.xxs),
      const Text(
        '继续会重新开启设备热点并传输剩余文件；丢弃不会删除已导出的文件。',
        style: TextStyle(
          color: AppColors.textSecondary,
          fontSize: 12,
          height: 1.4,
        ),
      ),
    ];

    if (actionsLocked) {
      children.add(const SizedBox(height: AppSpacing.xs));
      children.add(
        Text(
          _discarding ? '正在丢弃续传计划…' : '正在取消导出…',
          key: _pendingStatusKey,
          style: const TextStyle(color: AppColors.textSecondary, fontSize: 12),
        ),
      );
    } else if (activeJobs) {
      children.add(const SizedBox(height: AppSpacing.xs));
      if (verifying) {
        children.add(
          _pendingMessage(
            _pendingVerifyingKey,
            '正在校验文件完整性…',
            style: const TextStyle(
              color: AppColors.amber,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        );
        if (p.message.isNotEmpty && p.message != '正在校验文件完整性…') {
          children.add(const SizedBox(height: AppSpacing.xxs));
          children.add(
            Text(
              p.message,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
          );
        }
      } else if (preparing) {
        children.add(
          const Text(
            '正在准备继续导出…',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
        );
      } else {
        children.add(
          Text(
            p.message.isNotEmpty ? p.message : '正在继续导出…',
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 12,
            ),
          ),
        );
        if (p.phase == ExportPhase.transferring) {
          children.add(const SizedBox(height: AppSpacing.xs));
          children.add(
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: p.batchFraction,
                minHeight: 6,
                backgroundColor: AppColors.border,
                color: AppColors.accent,
              ),
            ),
          );
          if (p.totalFiles > 0) {
            children.add(const SizedBox(height: AppSpacing.xxs));
            children.add(
              Text(
                '文件 ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}',
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 11,
                ),
              ),
            );
          }
        }
        if (errorText != null) {
          children.add(const SizedBox(height: AppSpacing.xs));
          children.add(
            _pendingMessage(
              _pendingErrorKey,
              errorText,
              style: const TextStyle(color: AppColors.coral, fontSize: 12),
            ),
          );
        }
      }
    } else if (manualWait) {
      children.add(const SizedBox(height: AppSpacing.xs));
      if (p.message.isNotEmpty) {
        children.add(
          _pendingMessage(
            _pendingStatusKey,
            p.message,
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 12,
            ),
          ),
        );
      }
      final ssid = p.ssid;
      final password = p.password;
      if (ssid != null || password != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              if (ssid != null)
                Text(
                  'SSID：$ssid',
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              if (password != null)
                Text(
                  '密码：$password',
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
        );
      }
      if (errorText != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingErrorKey,
            errorText,
            style: const TextStyle(color: AppColors.coral, fontSize: 12),
          ),
        );
      }
    } else {
      if (errorText != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingErrorKey,
            errorText,
            style: const TextStyle(color: AppColors.coral, fontSize: 12),
          ),
        );
      }
      if (blockedReason != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingBlockedKey,
            blockedReason,
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),
        );
      }
    }

    children.add(const SizedBox(height: AppSpacing.sm));
    children.add(
      Wrap(
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.xs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          AccentButton(
            key: _pendingContinueKey,
            label: '继续',
            height: AppLayout.controlMd,
            expand: false,
            tooltip: continueTooltip,
            onPressed: continueEnabled
                ? (manualWait ? _startManualContinue : _startContinue)
                : null,
          ),
          AccentButton(
            key: _pendingDiscardKey,
            label: '丢弃',
            height: AppLayout.controlMd,
            expand: false,
            filled: false,
            color: AppColors.textMuted,
            onPressed: actionsLocked ? null : _discardPending,
          ),
          if (showCancel)
            AccentButton(
              key: _pendingCancelKey,
              label: '取消',
              height: AppLayout.controlMd,
              expand: false,
              filled: false,
              color: AppColors.textMuted,
              onPressed: actionsLocked ? null : _cancelBusy,
            ),
        ],
      ),
    );

    return SurfaceCard(
      key: _pendingBannerKey,
      borderColor: AppColors.amber.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }
}
