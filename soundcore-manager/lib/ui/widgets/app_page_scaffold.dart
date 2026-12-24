import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../theme/app_tokens.dart';

/// Thin page frame: visual-spec background, safe area and an optional title.
///
/// Phase 1 only introduces this component; existing screens keep their own
/// scaffolds until the later visual phases migrate them. [GradientScaffold]
/// stays as the legacy entry point.
class AppPageScaffold extends StatelessWidget {
  const AppPageScaffold({
    super.key,
    required this.child,
    this.title,
    this.appBar,
    this.actions,
    this.bottom,
    this.padding,
    this.maxContentWidth,
    this.contentPadding = AppSpacing.xl,
  });

  final Widget child;
  final String? title;
  final PreferredSizeWidget? appBar;

  /// Header actions for the self-built [AppBar]; ignored when [appBar] is
  /// supplied (that widget owns its own actions).
  final List<Widget>? actions;
  final Widget? bottom;
  final EdgeInsetsGeometry? padding;
  final double? maxContentWidth;

  /// Horizontal page padding used to left-align the title (and right-align
  /// the actions) with the centred body column.
  final double contentPadding;

  @override
  Widget build(BuildContext context) {
    final hasHeader = appBar != null || title != null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final paneWidth = constraints.maxWidth;
        final maxWidth = maxContentWidth;
        final centred = maxWidth == null || !paneWidth.isFinite
            ? 0.0
            : math.max(0.0, (paneWidth - maxWidth) / 2);
        final inset = centred + contentPadding;

        Widget body = child;
        if (padding != null) {
          body = Padding(padding: padding!, child: body);
        }
        if (maxWidth != null) {
          body = Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth),
              child: body,
            ),
          );
        }

        return Container(
          color: context.appColors.bg,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar:
                appBar ??
                (title == null
                    ? null
                    : AppBar(
                        titleSpacing: 0,
                        title: Padding(
                          padding: EdgeInsets.only(left: inset),
                          child: Tooltip(
                            message: title!,
                            child: Text(
                              title!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        actions: actions,
                        actionsPadding: EdgeInsets.only(right: inset),
                        titleTextStyle: AppType.pageTitle.copyWith(color: context.appColors.textPrimary),
                      )),
            body: SafeArea(top: !hasHeader, bottom: false, child: body),
            bottomNavigationBar: bottom,
          ),
        );
      },
    );
  }
}
