part of '../files_screen.dart';

/// Empty lists must still accept the same pull gesture as populated lists.
///
/// The hint is centred while it fits and scrolls instead of overflowing when
/// the window is short or the text scale is large.
class _ScrollableHint extends StatelessWidget {
  const _ScrollableHint({required this.hint});
  final Widget hint;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: constraints.maxHeight.isFinite ? constraints.maxHeight : 0,
        ),
        child: Center(child: hint),
      ),
    ),
  );
}

/// Initial catalog load: a quiet shimmer skeleton instead of a centered
/// spinner. The label stays so the existing copy/key contract is unchanged.
class _LoadingHint extends StatelessWidget {
  const _LoadingHint({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => CustomScrollView(
    physics: const AlwaysScrollableScrollPhysics(),
    slivers: [
      SliverPadding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.lg,
        ),
        sliver: SliverList(
          delegate: SliverChildListDelegate([
            const _SkeletonRow(height: 56),
            const _SkeletonRow(height: 64),
            const _SkeletonRow(height: 56),
            const SizedBox(height: AppSpacing.md),
            Text(label, textAlign: TextAlign.center, style: AppType.secondary.copyWith(color: context.appColors.textSecondary)),
          ]),
        ),
      ),
    ],
  );
}

class _SkeletonRow extends StatefulWidget {
  const _SkeletonRow({required this.height});

  final double height;

  @override
  State<_SkeletonRow> createState() => _SkeletonRowState();
}

class _SkeletonRowState extends State<_SkeletonRow>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 1200);

  late final AnimationController _shimmer;

  @override
  void initState() {
    super.initState();
    _shimmer = AnimationController(vsync: this, duration: _duration);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // §6.7: 1.2 s shimmer, static when reduce-motion is requested.
    if (MediaQuery.of(context).disableAnimations) {
      _shimmer.stop();
    } else if (!_shimmer.isAnimating) {
      _shimmer.repeat();
    }
  }

  @override
  void dispose() {
    _shimmer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final animated = !MediaQuery.of(context).disableAnimations;
    return AnimatedBuilder(
      key: ValueKey(
        animated ? 'library-skeleton-shimmer' : 'library-skeleton-static',
      ),
      animation: _shimmer,
      builder: (context, _) {
        final shift = _shimmer.value * 4 - 2;
        return Container(
          height: widget.height,
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: Row(
            children: [
              _SkeletonBlock(
                width: 32,
                height: 32,
                radius: AppRadius.controlBorder,
                animated: animated,
                shift: shift,
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _SkeletonBlock(
                      height: 10,
                      radius: AppRadius.chipBorder,
                      animated: animated,
                      shift: shift,
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    FractionallySizedBox(
                      widthFactor: 0.55,
                      child: _SkeletonBlock(
                        height: 8,
                        radius: AppRadius.chipBorder,
                        animated: animated,
                        shift: shift,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SkeletonBlock extends StatelessWidget {
  const _SkeletonBlock({
    this.width,
    required this.height,
    required this.radius,
    required this.animated,
    required this.shift,
  });

  final double? width;
  final double height;
  final BorderRadius radius;
  final bool animated;
  final double shift;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: animated ? null : context.appColors.surfaceAlt,
        borderRadius: radius,
        gradient: animated
            ? LinearGradient(
                begin: Alignment(shift, 0),
                end: Alignment(shift + 1.2, 0),
                colors: [
                  context.appColors.surfaceAlt,
                  context.appColors.surface,
                  context.appColors.surfaceAlt,
                ],
              )
            : null,
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({
    required this.icon,
    required this.title,
    required this.body,
    this.productImage,
    this.action,
  });

  final IconData icon;
  final String title;
  final String body;
  final String? productImage;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (productImage != null)
                Image.asset(
                  productImage!,
                  height: 64,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) =>
                      Icon(icon, size: 28, color: context.appColors.iconMuted),
                )
              else
                Icon(icon, size: 28, color: context.appColors.iconMuted),
              const SizedBox(height: AppSpacing.md),
              Text(
                title,
                textAlign: TextAlign.center,
                style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary),
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                body,
                textAlign: TextAlign.center,
                style: AppType.body.copyWith(color: context.appColors.textSecondary),
              ),
              if (action != null) ...[
                const SizedBox(height: AppSpacing.sm),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Pull-to-refresh wrapper that omits the animated spinner when the system
/// asks for reduced motion while keeping the same drag-to-refresh callback.
class _RefreshArea extends StatelessWidget {
  const _RefreshArea({
    required this.refreshKey,
    required this.onRefresh,
    required this.notificationPredicate,
    required this.child,
  });

  final Key refreshKey;
  final Future<void> Function() onRefresh;
  final bool Function(ScrollNotification) notificationPredicate;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return RefreshIndicator.noSpinner(
        key: refreshKey,
        onRefresh: onRefresh,
        notificationPredicate: notificationPredicate,
        child: child,
      );
    }
    return RefreshIndicator(
      key: refreshKey,
      onRefresh: onRefresh,
      notificationPredicate: notificationPredicate,
      child: child,
    );
  }
}

/// Gives a list row its own focus node and a keyboard shortcut scope without
/// adding a Tab stop of its own.
class _RowKeyGuard extends StatefulWidget {
  const _RowKeyGuard({required this.onKeyEvent, required this.builder});

  final KeyEventResult Function(FocusNode rowFocusNode, KeyEvent event)
  onKeyEvent;
  final Widget Function(BuildContext context, FocusNode rowFocusNode) builder;

  @override
  State<_RowKeyGuard> createState() => _RowKeyGuardState();
}

class _RowKeyGuardState extends State<_RowKeyGuard> {
  final FocusNode _rowFocusNode = FocusNode(debugLabel: 'recording-row');

  @override
  void dispose() {
    _rowFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => widget.onKeyEvent(_rowFocusNode, event),
      child: widget.builder(context, _rowFocusNode),
    );
  }
}

bool _focusIsInEditable() {
  final focusContext = FocusManager.instance.primaryFocus?.context;
  if (focusContext == null) return false;
  var found = focusContext.widget is EditableText;
  if (found) return true;
  focusContext.visitAncestorElements((element) {
    if (element.widget is EditableText) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

Widget _deviceRowSpinner({
  required bool reduceMotion,
  required Color color,
  required double strokeWidth,
  required IconData staticIcon,
}) {
  if (reduceMotion) {
    return ConstrainedBox(
      constraints: const BoxConstraints.tightFor(width: 20, height: 20),
      child: Center(child: Icon(staticIcon, size: 18, color: color)),
    );
  }
  return SizedBox.square(
    dimension: 20,
    child: CircularProgressIndicator(strokeWidth: strokeWidth, color: color),
  );
}
