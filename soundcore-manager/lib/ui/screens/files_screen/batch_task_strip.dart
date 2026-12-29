import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_l10n.dart';
import '../../../state/recorder_controller.dart';
import '../../../theme/app_tokens.dart';
import 'batch_task_view.dart';

const double _stripMinHeight = 48;
const double _stripHorizontalPadding = AppSpacing.md * 2;
const double _stripVerticalPadding = AppSpacing.sm * 2;
const double _titleBarGap = 6;
const double _barHeight = 4;
const double _iconSize = 16;
const double _rowGap = 8;
const double _iconTitleGap = 6;

const ValueKey<String> _titleKey = ValueKey('batch-task-strip-title');
const ValueKey<String> _counterKey = ValueKey('batch-task-strip-counter');
const ValueKey<String> _barKey = ValueKey('batch-task-strip-bar');
const ValueKey<String> _retryKey = ValueKey('batch-task-strip-retry');
const ValueKey<String> _dismissKey = ValueKey('batch-task-strip-dismiss');
const ValueKey<String> _deviceStopKey = ValueKey('device-download-stop');
const ValueKey<String> _localStopKey = ValueKey('local-transcribe-stop');

enum _StripIcon { none, check, warning, danger }

class _StripCopy {
  const _StripCopy({
    required this.icon,
    required this.title,
    this.counter,
    this.hint,
    this.retryLabel,
  });

  final _StripIcon icon;
  final String title;
  final String? counter;
  final String? hint;
  final String? retryLabel;
}

enum _Row2Mode {
  none,
  retryOnly,
  hintOnly,
  hintAndRetryInline,
  hintAndRetryStacked,
}

class _StripLayout {
  const _StripLayout({
    required this.copy,
    required this.contentWidth,
    required this.counterWidth,
    required this.stopWidth,
    required this.retryWidth,
    required this.showStop,
    required this.showRetry,
    required this.singleRowWithStop,
    required this.row2Mode,
    required this.semanticsLabel,
    required this.contentHeight,
  });

  final _StripCopy copy;
  final double contentWidth;
  final double counterWidth;
  final double stopWidth;
  final double retryWidth;
  final bool showStop;
  final bool showRetry;
  final bool singleRowWithStop;
  final _Row2Mode row2Mode;
  final String semanticsLabel;
  final double contentHeight;
}

_StripCopy _resolveCopy(AppLocalizations l, BatchTaskView view) {
  final counter = view.phase == BatchTaskPhase.running && view.total > 0
      ? '${view.index} / ${view.total}'
      : null;
  switch (view.kind) {
    case BatchTaskKind.deviceDelete:
      switch (view.phase) {
        case BatchTaskPhase.preparing:
          return _StripCopy(
            icon: _StripIcon.none,
            title: l.batchTaskDeviceDeletePreparing,
            counter: counter,
          );
        case BatchTaskPhase.running:
          return _StripCopy(
            icon: _StripIcon.none,
            title: l.batchTaskDeviceDeleteRunning,
            counter: counter,
          );
        case BatchTaskPhase.verifying:
          return _StripCopy(
            icon: _StripIcon.none,
            title: l.batchTaskDeviceDeleteVerifying,
            counter: counter,
          );
        case BatchTaskPhase.succeeded:
          return _StripCopy(
            icon: _StripIcon.check,
            title: l.batchTaskDeviceDeleteSucceeded(view.deleted),
            counter: counter,
          );
        case BatchTaskPhase.partial:
          return _StripCopy(
            icon: _StripIcon.warning,
            title: l.batchTaskDeviceDeletePartial(view.deleted, view.failed),
            counter: counter,
            hint: l.batchTaskDeviceDeletePartialHint,
            retryLabel: l.libraryRetryUnconfirmed,
          );
        case BatchTaskPhase.failed:
          final failure = view.failure;
          return _StripCopy(
            icon: _StripIcon.danger,
            title: l.batchTaskDeviceDeleteFailed,
            counter: counter,
            hint: failure == null
                ? null
                : switch (failure) {
                    DeviceDeleteFailure.notConnected ||
                    DeviceDeleteFailure.disconnected =>
                      l.batchTaskDeviceDeleteFailedLink,
                    DeviceDeleteFailure.locked =>
                      l.batchTaskDeviceDeleteFailedLocked,
                    DeviceDeleteFailure.notConfirmed ||
                    DeviceDeleteFailure.ackRejected =>
                      l.batchTaskDeviceDeleteFailedUnconfirmed,
                    DeviceDeleteFailure.busy =>
                      l.batchTaskDeviceDeleteFailedBusy,
                  },
            retryLabel: l.libraryRetry,
          );
      }
    case BatchTaskKind.localDelete:
      switch (view.phase) {
        case BatchTaskPhase.preparing:
          return _StripCopy(
            icon: _StripIcon.none,
            title: l.batchTaskLocalDeletePreparing,
            counter: counter,
          );
        case BatchTaskPhase.running:
          return _StripCopy(
            icon: _StripIcon.none,
            title: l.batchTaskLocalDeleteRunning,
            counter: counter,
          );
        case BatchTaskPhase.verifying:
          return _StripCopy(
            icon: _StripIcon.none,
            title: l.batchTaskLocalDeletePreparing,
            counter: counter,
          );
        case BatchTaskPhase.succeeded:
          return _StripCopy(
            icon: _StripIcon.check,
            title: l.libraryDeletedCount(view.deleted),
            counter: counter,
          );
        case BatchTaskPhase.partial:
          return _StripCopy(
            icon: _StripIcon.warning,
            title: l.libraryDeletedWithFailures(view.deleted, view.failed),
            counter: counter,
            retryLabel: l.libraryRetry,
          );
        case BatchTaskPhase.failed:
          return _StripCopy(
            icon: _StripIcon.danger,
            title: l.batchTaskLocalDeleteFailed(view.failed),
            counter: counter,
            retryLabel: l.libraryRetry,
          );
      }
    case BatchTaskKind.bleDownload:
      return _stopCapableCopy(
        phase: view.phase,
        cancelRequested: view.cancelRequested,
        index: view.index,
        counter: counter,
        preparingTitle: l.libraryBatchPreparing,
        stoppingTitle: l.libraryBatchStopping,
        stoppingCurrentTitle: l.libraryBatchStoppingCurrentItem,
        runningTitle: l.batchTaskDownloadingLabel(view.label ?? ''),
      );
    case BatchTaskKind.localTranscribe:
      return _stopCapableCopy(
        phase: view.phase,
        cancelRequested: view.cancelRequested,
        index: view.index,
        counter: counter,
        preparingTitle: l.libraryBatchTranscribePreparing,
        stoppingTitle: l.libraryBatchTranscribeStopping,
        stoppingCurrentTitle: l.libraryBatchTranscribeStoppingCurrentItem,
        runningTitle: l.batchTaskTranscribingLabel(view.label ?? ''),
      );
  }
}

/// Download and transcription share the preparing / running / stopping copy
/// pattern with the legacy batch texts; every other phase falls back to the
/// preparing copy.
_StripCopy _stopCapableCopy({
  required BatchTaskPhase phase,
  required bool cancelRequested,
  required int index,
  required String? counter,
  required String preparingTitle,
  required String stoppingTitle,
  required String stoppingCurrentTitle,
  required String runningTitle,
}) {
  final fallback = cancelRequested ? stoppingTitle : preparingTitle;
  switch (phase) {
    case BatchTaskPhase.preparing:
      return _StripCopy(
        icon: _StripIcon.none,
        title: fallback,
        counter: counter,
      );
    case BatchTaskPhase.running:
      final title = cancelRequested
          ? (index > 0 ? stoppingCurrentTitle : stoppingTitle)
          : runningTitle;
      return _StripCopy(icon: _StripIcon.none, title: title, counter: counter);
    case BatchTaskPhase.verifying:
    case BatchTaskPhase.succeeded:
    case BatchTaskPhase.partial:
    case BatchTaskPhase.failed:
      return _StripCopy(
        icon: _StripIcon.none,
        title: fallback,
        counter: counter,
      );
  }
}

_StripLayout _computeLayout(
  BuildContext context,
  BatchTaskView view,
  double availableWidth,
) {
  final l = context.l10n;
  final copy = _resolveCopy(l, view);
  final textScaler = MediaQuery.textScalerOf(context);
  final textDirection = Directionality.of(context);
  final locale = Localizations.maybeLocaleOf(context);
  final baseStyle = DefaultTextStyle.of(context).style;
  final contentWidth = math.max(0.0, availableWidth);

  double singleLineWidth(String text, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: textDirection,
      textScaler: textScaler,
      locale: locale,
    )..layout(maxWidth: double.infinity);
    final width = painter.width;
    painter.dispose();
    return width;
  }

  double measureHeight(
    String text,
    TextStyle style,
    double width,
    int maxLines,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      ellipsis: '\u2026',
      textDirection: textDirection,
      textScaler: textScaler,
      locale: locale,
    )..layout(maxWidth: math.max(0.0, width));
    final height = painter.height;
    painter.dispose();
    return height;
  }

  final titleStyle = baseStyle.merge(AppType.button);
  final hintStyle = baseStyle.merge(AppType.secondary);
  final counterStyle = baseStyle.merge(
    AppType.button.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
  );

  final titleLineH = textScaler.scale(13) * 18 / 13;
  final sideH = math.max(32.0, titleLineH);
  final maxSideW = math.max(44.0, contentWidth - _rowGap);
  double sideWidth(String label) {
    final width = singleLineWidth(label, titleStyle);
    return math.min(math.max(44.0, width.ceilToDouble() + 16), maxSideW);
  }

  final counter = copy.counter;
  final counterW = counter == null
      ? 0.0
      : singleLineWidth(counter, counterStyle).ceilToDouble();
  final showStop = view.isActive && view.isStopCapable;
  final stopW = showStop ? sideWidth(l.libraryStop) : 0.0;
  final showRetry = view.canRetry && copy.retryLabel != null;
  final retryW = showRetry ? sideWidth(copy.retryLabel!) : 0.0;

  double titleWidth({required bool side}) => math.max(
    0.0,
    contentWidth -
        (counter != null ? counterW + _rowGap : 0) -
        (side ? stopW + _rowGap : 0),
  );
  double titleHeight(double width) =>
      measureHeight(copy.title, titleStyle, width, 2);
  double hintHeight(double width) {
    final hint = copy.hint;
    if (hint == null) return 0;
    return measureHeight(hint, hintStyle, width, 3);
  }

  var singleRowWithStop = false;
  var row2Mode = _Row2Mode.none;
  final double contentHeight;
  if (view.isActive) {
    if (showStop) {
      singleRowWithStop =
          contentWidth - _rowGap - stopW >=
          (counter != null ? counterW + _rowGap : 0) + 52;
      if (singleRowWithStop) {
        final rowH = math.max(
          titleHeight(titleWidth(side: true)),
          counter != null ? titleLineH : 0.0,
        );
        contentHeight = math.max(rowH + _titleBarGap + _barHeight, sideH);
      } else {
        final rowH = math.max(
          titleHeight(titleWidth(side: false)),
          counter != null ? titleLineH : 0.0,
        );
        contentHeight = rowH + _titleBarGap + sideH;
      }
    } else {
      final rowH = math.max(
        titleHeight(titleWidth(side: false)),
        counter != null ? titleLineH : 0.0,
      );
      contentHeight = rowH + _titleBarGap + _barHeight;
    }
  } else if (view.phase == BatchTaskPhase.succeeded) {
    contentHeight = math.max(
      titleHeight(math.max(0.0, contentWidth - 62)),
      32.0,
    );
  } else {
    final row1H = math.max(titleHeight(math.max(0.0, contentWidth - 62)), 32.0);
    final hint = copy.hint;
    if (showRetry && hint == null) {
      row2Mode = _Row2Mode.retryOnly;
    } else if (showRetry && hint != null) {
      row2Mode = retryW + _rowGap > contentWidth * 0.5
          ? _Row2Mode.hintAndRetryStacked
          : _Row2Mode.hintAndRetryInline;
    } else if (hint != null) {
      row2Mode = _Row2Mode.hintOnly;
    }
    final double row2H;
    switch (row2Mode) {
      case _Row2Mode.none:
        row2H = 0;
      case _Row2Mode.retryOnly:
        row2H = sideH;
      case _Row2Mode.hintOnly:
        row2H = hintHeight(contentWidth);
      case _Row2Mode.hintAndRetryStacked:
        row2H = hintHeight(contentWidth) + AppSpacing.xs + sideH;
      case _Row2Mode.hintAndRetryInline:
        row2H = math.max(
          hintHeight(math.max(0.0, contentWidth - _rowGap - retryW)),
          sideH,
        );
    }
    contentHeight = row1H + row2H;
  }

  final semanticsLabel = view.phase == BatchTaskPhase.running && view.total > 0
      ? l.batchTaskItemSemantics(view.index, view.total)
      : copy.title;

  return _StripLayout(
    copy: copy,
    contentWidth: contentWidth,
    counterWidth: counterW,
    stopWidth: stopW,
    retryWidth: retryW,
    showStop: showStop,
    showRetry: showRetry,
    singleRowWithStop: singleRowWithStop,
    row2Mode: row2Mode,
    semanticsLabel: semanticsLabel,
    contentHeight: contentHeight,
  );
}

/// Pinned inline batch task strip for device delete, local delete, BLE batch
/// download and batch transcription.
///
/// The widget owns the dwell / fade timing of the succeeded state and
/// animates phase switches; the parent owns the task lifecycle and supplies
/// the actions it wants to expose.
class BatchTaskStrip extends StatefulWidget {
  const BatchTaskStrip({
    super.key,
    required this.view,
    this.onStop,
    this.onRetry,
    required this.onDismiss,
    this.onAutoDismiss,
  });

  final BatchTaskView view;

  /// Stop callback for the stop-capable kinds (download / transcription).
  final VoidCallback? onStop;

  /// Retry callback for terminal delete kinds.
  final VoidCallback? onRetry;

  /// Close button and tap on a succeeded strip.
  final VoidCallback onDismiss;

  /// Called once after the 4 s succeeded dwell (and fade unless reduce motion
  /// is on).
  final VoidCallback? onAutoDismiss;

  /// Painted height at [maxWidth], matching the row formulas used by [build].
  static double heightFor(
    BuildContext context,
    BatchTaskView view, {
    required double maxWidth,
  }) {
    final contentWidth = math.max(0.0, maxWidth - _stripHorizontalPadding);
    final layout = _computeLayout(context, view, contentWidth);
    return math.max(
      _stripMinHeight,
      _stripVerticalPadding + layout.contentHeight,
    );
  }

  @override
  State<BatchTaskStrip> createState() => _BatchTaskStripState();
}

class _BatchTaskStripState extends State<BatchTaskStrip> {
  static const Duration _dwell = Duration(seconds: 4);

  bool _fadingOut = false;
  bool _autoDismissed = false;
  bool _reduceMotion = false;
  Timer? _dwellTimer;

  @override
  void initState() {
    super.initState();
    if (widget.view.phase == BatchTaskPhase.succeeded) {
      _startDwell();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
  }

  @override
  void didUpdateWidget(covariant BatchTaskStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.view.phase != BatchTaskPhase.succeeded) {
      _cancelDwell();
      _fadingOut = false;
      _autoDismissed = false;
      return;
    }
    final wasSucceeded = oldWidget.view.phase == BatchTaskPhase.succeeded;
    if (!wasSucceeded || oldWidget.view.runEpoch != widget.view.runEpoch) {
      _cancelDwell();
      _fadingOut = false;
      _autoDismissed = false;
      _startDwell();
    }
  }

  @override
  void dispose() {
    _cancelDwell();
    super.dispose();
  }

  void _startDwell() {
    _dwellTimer = Timer(_dwell, _handleDwellElapsed);
  }

  void _cancelDwell() {
    _dwellTimer?.cancel();
    _dwellTimer = null;
  }

  void _handleDwellElapsed() {
    _dwellTimer = null;
    if (!mounted || widget.view.phase != BatchTaskPhase.succeeded) return;
    final onAutoDismiss = widget.onAutoDismiss;
    if (onAutoDismiss == null) return;
    if (_reduceMotion) {
      _autoDismissed = true;
      onAutoDismiss();
      return;
    }
    setState(() {
      _fadingOut = true;
    });
  }

  void _handleFadeEnd() {
    if (!_fadingOut || _autoDismissed) return;
    if (!mounted) return;
    _autoDismissed = true;
    widget.onAutoDismiss?.call();
  }

  void _handleDismiss() {
    if (_fadingOut) return;
    _cancelDwell();
    widget.onDismiss();
  }

  void _handleRetry() {
    if (_fadingOut) return;
    widget.onRetry?.call();
  }

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    assert(
      widget.onStop == null || view.isStopCapable,
      'delete tasks have no stop action',
    );
    assert(
      widget.onRetry == null ||
          (view.isTerminal &&
              (view.kind == BatchTaskKind.deviceDelete ||
                  view.kind == BatchTaskKind.localDelete)),
      'retry is only available on terminal delete tasks',
    );
    final colors = context.appColors;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: view.phase == BatchTaskPhase.succeeded && !_fadingOut
          ? _handleDismiss
          : null,
      child: AnimatedOpacity(
        opacity: _fadingOut ? 0.0 : 1.0,
        duration: _reduceMotion ? Duration.zero : AppMotion.standard,
        curve: AppMotion.curve,
        alwaysIncludeSemantics: true,
        onEnd: _handleFadeEnd,
        child: Container(
          constraints: const BoxConstraints(minHeight: _stripMinHeight),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.sm,
          ),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: AppRadius.controlBorder,
          ),
          foregroundDecoration: BoxDecoration(
            borderRadius: AppRadius.controlBorder,
            border: Border.all(color: colors.border),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final double contentWidth;
              final Widget body;
              if (constraints.hasBoundedWidth) {
                contentWidth = constraints.maxWidth;
                final layout = _computeLayout(context, view, contentWidth);
                body = _buildBody(context, layout);
              } else {
                contentWidth = math.max(
                  0.0,
                  MediaQuery.sizeOf(context).width - _stripHorizontalPadding,
                );
                final layout = _computeLayout(context, view, contentWidth);
                body = SizedBox(
                  width: contentWidth,
                  child: _buildBody(context, layout),
                );
              }
              return AnimatedSwitcher(
                duration: _reduceMotion ? Duration.zero : AppMotion.standard,
                switchInCurve: AppMotion.curve,
                switchOutCurve: AppMotion.curve,
                transitionBuilder: (child, animation) =>
                    FadeTransition(opacity: animation, child: child),
                child: KeyedSubtree(
                  key: ValueKey<BatchTaskPhase>(view.phase),
                  child: body,
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, _StripLayout layout) {
    final colors = context.appColors;
    final view = widget.view;
    if (view.isActive) {
      final titleRow = _buildTitleRow(context, layout, colors);
      final bar = _buildBar(context);
      if (!layout.showStop) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            titleRow,
            const SizedBox(height: _titleBarGap),
            bar,
          ],
        );
      }
      final stopButton = _buildActionButton(
        context,
        key: view.kind == BatchTaskKind.bleDownload
            ? _deviceStopKey
            : _localStopKey,
        label: context.l10n.libraryStop,
        width: layout.stopWidth,
        onPressed: widget.onStop != null && !view.cancelRequested
            ? widget.onStop
            : null,
      );
      if (layout.singleRowWithStop) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  titleRow,
                  const SizedBox(height: _titleBarGap),
                  bar,
                ],
              ),
            ),
            const SizedBox(width: _rowGap),
            stopButton,
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          titleRow,
          const SizedBox(height: _titleBarGap),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(child: bar),
              const SizedBox(width: _rowGap),
              stopButton,
            ],
          ),
        ],
      );
    }
    final row1 = _buildTerminalRow(context, layout, colors);
    if (view.phase == BatchTaskPhase.succeeded ||
        layout.row2Mode == _Row2Mode.none) {
      return row1;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [row1, _buildRow2(context, layout, colors)],
    );
  }

  Widget _buildTitleRow(
    BuildContext context,
    _StripLayout layout,
    AppThemeColors colors,
  ) {
    final copy = layout.copy;
    final titleStyle = AppType.button.copyWith(
      color: widget.view.phase == BatchTaskPhase.failed
          ? colors.dangerText
          : colors.textPrimary,
    );
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Text(
            copy.title,
            key: _titleKey,
            style: titleStyle,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (copy.counter != null) ...[
          const SizedBox(width: _rowGap),
          SizedBox(
            width: layout.counterWidth,
            child: Text(
              copy.counter!,
              key: _counterKey,
              style: AppType.button.copyWith(
                color: colors.textSecondary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              maxLines: 1,
              softWrap: false,
            ),
          ),
        ],
      ],
    );
    return Semantics(
      container: true,
      liveRegion: true,
      label: layout.semanticsLabel,
      excludeSemantics: true,
      child: row,
    );
  }

  Widget _buildTerminalRow(
    BuildContext context,
    _StripLayout layout,
    AppThemeColors colors,
  ) {
    final copy = layout.copy;
    final titleStyle = AppType.button.copyWith(
      color: widget.view.phase == BatchTaskPhase.failed
          ? colors.dangerText
          : colors.textPrimary,
    );
    final Widget? icon = switch (copy.icon) {
      _StripIcon.check => Icon(
        Icons.check_rounded,
        size: _iconSize,
        color: colors.success,
      ),
      _StripIcon.warning => Icon(
        Icons.warning_amber_rounded,
        size: _iconSize,
        color: colors.warning,
      ),
      _StripIcon.danger => Icon(
        Icons.error_outline_rounded,
        size: _iconSize,
        color: colors.danger,
      ),
      _StripIcon.none => null,
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Semantics(
            container: true,
            liveRegion: true,
            label: layout.semanticsLabel,
            excludeSemantics: true,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: _iconSize,
                  height: _iconSize,
                  child: icon == null ? null : ExcludeSemantics(child: icon),
                ),
                const SizedBox(width: _iconTitleGap),
                Expanded(
                  child: Text(
                    copy.title,
                    key: _titleKey,
                    style: titleStyle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: _rowGap),
        _buildDismissButton(context),
      ],
    );
  }

  Widget _buildRow2(
    BuildContext context,
    _StripLayout layout,
    AppThemeColors colors,
  ) {
    final hint = layout.copy.hint;
    final Widget? retry = layout.showRetry
        ? _buildActionButton(
            context,
            key: _retryKey,
            label: layout.copy.retryLabel!,
            width: layout.retryWidth,
            onPressed: widget.onRetry == null ? null : _handleRetry,
          )
        : null;
    switch (layout.row2Mode) {
      case _Row2Mode.retryOnly:
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [const Spacer(), retry!],
        );
      case _Row2Mode.hintOnly:
        return _buildHintText(hint!, colors);
      case _Row2Mode.hintAndRetryInline:
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(child: _buildHintText(hint!, colors)),
            const SizedBox(width: _rowGap),
            retry!,
          ],
        );
      case _Row2Mode.hintAndRetryStacked:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildHintText(hint!, colors),
            const SizedBox(height: AppSpacing.xs),
            Align(alignment: Alignment.centerRight, child: retry!),
          ],
        );
      case _Row2Mode.none:
        return const SizedBox.shrink();
    }
  }

  Widget _buildHintText(String hint, AppThemeColors colors) => Text(
    hint,
    style: AppType.secondary.copyWith(color: colors.textSecondary),
    maxLines: 3,
    overflow: TextOverflow.ellipsis,
  );

  Widget _buildActionButton(
    BuildContext context, {
    required Key key,
    required String label,
    required double width,
    required VoidCallback? onPressed,
  }) {
    final colors = context.appColors;
    return SizedBox(
      width: width,
      child: TextButton(
        key: key,
        onPressed: onPressed,
        style:
            TextButton.styleFrom(
              minimumSize: const Size(44, 32),
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.standard,
              textStyle: AppType.button,
            ).copyWith(
              foregroundColor: WidgetStateProperty.resolveWith(
                (states) => states.contains(WidgetState.disabled)
                    ? colors.textSecondary
                    : colors.accentHover,
              ),
            ),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: math.max(0.0, width - 16)),
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }

  Widget _buildDismissButton(BuildContext context) {
    final colors = context.appColors;
    final l = context.l10n;
    return IconButton(
      key: _dismissKey,
      tooltip: l.commonClose,
      onPressed: _handleDismiss,
      icon: Icon(
        Icons.close_rounded,
        size: _iconSize,
        color: colors.textSecondary,
      ),
      style: IconButton.styleFrom(
        fixedSize: const Size(32, 32),
        minimumSize: const Size(32, 32),
        maximumSize: const Size(32, 32),
        padding: EdgeInsets.zero,
        iconSize: _iconSize,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
        shape: const RoundedRectangleBorder(borderRadius: AppRadius.chipBorder),
        foregroundColor: colors.textSecondary,
      ),
    );
  }

  Widget _buildBar(BuildContext context) {
    final colors = context.appColors;
    final fraction = widget.view.fraction;
    final Widget bar;
    if (fraction != null) {
      bar = LinearProgressIndicator(
        key: _barKey,
        value: fraction,
        minHeight: _barHeight,
        backgroundColor: colors.border,
        color: colors.accent,
      );
    } else if (_reduceMotion) {
      bar = Container(
        key: _barKey,
        height: _barHeight,
        color: colors.border,
        child: FractionallySizedBox(
          widthFactor: 0.3,
          alignment: Alignment.centerLeft,
          child: ColoredBox(color: colors.accent),
        ),
      );
    } else {
      bar = LinearProgressIndicator(
        key: _barKey,
        value: null,
        minHeight: _barHeight,
        backgroundColor: colors.border,
        color: colors.accent,
      );
    }
    return ClipRRect(borderRadius: BorderRadius.circular(2), child: bar);
  }
}
