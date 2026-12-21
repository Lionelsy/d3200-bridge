import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart'
    show KeyDownEvent, KeyRepeatEvent, KeyUpEvent, LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../../l10n/app_l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/widgets.dart';

/// Wide/medium workbench split: a resizable library pane, an 8 pt drag handle
/// with a 1 pt divider, and a detail pane that always keeps room for its
/// content.
///
/// The caller owns [width] so a layout rebuild never drops the pane width
/// preference. Dragging previews the width locally and only writes the
/// notifier and reports a commit once on release when the effective width
/// changed; keyboard/semantic steps commit directly. Layout clamping never
/// writes the preference.
class WorkbenchSplit extends StatefulWidget {
  const WorkbenchSplit({
    super.key,
    required this.width,
    required this.listPane,
    required this.detailPane,
    required this.onWidthCommitted,
    this.minWidth = AppLayout.listPaneMinWidth,
    this.maxWidth = AppLayout.listPaneMaxWidth,
    this.handleWidth = AppLayout.listPaneHandleWidth,
  });

  /// Preferred list pane width. Clamped to the available range at layout time.
  final ValueNotifier<double> width;

  final Widget listPane;
  final Widget detailPane;

  /// Called with the new preferred width when a drag ends or a keyboard /
  /// semantic step commits a width. Layout-only clamping never calls this.
  final ValueChanged<double> onWidthCommitted;

  final double minWidth;
  final double maxWidth;
  final double handleWidth;

  @override
  State<WorkbenchSplit> createState() => _WorkbenchSplitState();
}

class _WorkbenchSplitState extends State<WorkbenchSplit> {
  /// Transient drag width; never written to the caller's preference.
  double? _dragPreviewWidth;

  void _setDragPreview(double? width) {
    if (_dragPreviewWidth == width) return;
    setState(() => _dragPreviewWidth = width);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth;
        final maxAllowed = math.min(
          widget.maxWidth,
          math.max(
            0.0,
            available - widget.handleWidth - AppLayout.detailMinWidth,
          ),
        );
        final minAllowed = math.min(widget.minWidth, maxAllowed);
        return ValueListenableBuilder<double>(
          valueListenable: widget.width,
          builder: (context, preferred, _) {
            final preferredEffective = preferred
                .clamp(minAllowed, maxAllowed)
                .toDouble();
            final preview = _dragPreviewWidth;
            final effective = preview == null
                ? preferredEffective
                : preview.clamp(minAllowed, maxAllowed).toDouble();
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(width: effective, child: widget.listPane),
                _PaneHandle(
                  width: widget.width,
                  previewWidth: preview,
                  minAllowed: minAllowed,
                  maxAllowed: maxAllowed,
                  handleWidth: widget.handleWidth,
                  onDragPreview: _setDragPreview,
                  onWidthCommitted: widget.onWidthCommitted,
                ),
                Expanded(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: AppLayout.detailMinWidth,
                    ),
                    child: widget.detailPane,
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _PaneHandle extends StatefulWidget {
  const _PaneHandle({
    required this.width,
    required this.previewWidth,
    required this.minAllowed,
    required this.maxAllowed,
    required this.handleWidth,
    required this.onDragPreview,
    required this.onWidthCommitted,
  });

  final ValueNotifier<double> width;
  final double? previewWidth;
  final double minAllowed;
  final double maxAllowed;
  final double handleWidth;
  final ValueChanged<double?> onDragPreview;
  final ValueChanged<double> onWidthCommitted;

  @override
  State<_PaneHandle> createState() => _PaneHandleState();
}

class _PaneHandleState extends State<_PaneHandle> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'workbench-pane-handle');
  bool _focused = false;
  double? _dragStartWidth;
  double? _dragCurrentWidth;
  double _dragAccum = 0;

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  double _effective() {
    final raw = widget.previewWidth ?? widget.width.value;
    return raw.clamp(widget.minAllowed, widget.maxAllowed).toDouble();
  }

  void _step(double delta) {
    final current = _effective();
    final next = (current + delta)
        .clamp(widget.minAllowed, widget.maxAllowed)
        .toDouble();
    if (next == current) return;
    widget.width.value = next;
    widget.onWidthCommitted(next);
  }

  void _onDragStart(DragStartDetails details) {
    final start = _effective();
    _dragStartWidth = start;
    _dragCurrentWidth = start;
    _dragAccum = 0;
    widget.onDragPreview(start);
    _focusNode.requestFocus();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final start = _dragStartWidth;
    if (start == null) return;
    _dragAccum += details.primaryDelta ?? 0;
    final next = (start + _dragAccum)
        .clamp(widget.minAllowed, widget.maxAllowed)
        .toDouble();
    _dragCurrentWidth = next;
    widget.onDragPreview(next);
  }

  void _onDragEnd() {
    final start = _dragStartWidth;
    final current = _dragCurrentWidth;
    _dragStartWidth = null;
    _dragCurrentWidth = null;
    widget.onDragPreview(null);
    if (start == null || current == null) return;
    if (current != start) {
      widget.width.value = current;
      widget.onWidthCommitted(current);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _step(-AppSpacing.sm);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _step(AppSpacing.sm);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _valueLabel(double width) => '${width.round()}';

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final effective = _effective();
    final increased = _valueLabel(
      (effective + AppSpacing.sm)
          .clamp(widget.minAllowed, widget.maxAllowed)
          .toDouble(),
    );
    final decreased = _valueLabel(
      (effective - AppSpacing.sm)
          .clamp(widget.minAllowed, widget.maxAllowed)
          .toDouble(),
    );
    return SizedBox(
      width: widget.handleWidth,
      child: Semantics(
        container: true,
        slider: true,
        label: l.homePaneHandleLabel,
        value: _valueLabel(effective),
        increasedValue: increased,
        decreasedValue: decreased,
        hint: l.homePaneHandleHint,
        onIncrease: () => _step(AppSpacing.sm),
        onDecrease: () => _step(-AppSpacing.sm),
        child: Tooltip(
          message: l.homePaneHandleTooltip,
          child: Focus(
            focusNode: _focusNode,
            onKeyEvent: _onKey,
            onFocusChange: (focused) {
              if (focused != _focused) {
                setState(() => _focused = focused);
              }
            },
            child: AppFocusRing(
              focused: _focused,
              borderRadius: AppRadius.controlBorder,
              drawInside: true,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  key: const ValueKey('workbench-pane-handle'),
                  behavior: HitTestBehavior.opaque,
                  dragStartBehavior: DragStartBehavior.down,
                  onTap: _focusNode.requestFocus,
                  onHorizontalDragStart: _onDragStart,
                  onHorizontalDragUpdate: _onDragUpdate,
                  onHorizontalDragEnd: (_) => _onDragEnd(),
                  onHorizontalDragCancel: _onDragEnd,
                  child: Center(
                    child: SizedBox(
                      key: const ValueKey('workbench-pane-divider'),
                      width: 1,
                      height: double.infinity,
                      child: const ColoredBox(color: AppColors.border),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
