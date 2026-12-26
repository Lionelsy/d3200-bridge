import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../../platform/window_preferences_service.dart';

/// Marks a titlebar strip on macOS so dragging moves the native window and
/// double-clicking empty titlebar space runs the system titlebar action.
///
/// The [onDoubleTap] detector sits in a background [Stack] layer behind
/// [child] so interactive descendants (buttons, menus) win clicks immediately
/// with zero 300 ms double-tap disambiguation delay and never trigger window
/// zoom on rapid clicks. The outer translucent [onPanStart] lets dragging work
/// across both empty space and non-interactive title text (including titles
/// wrapped in [Tooltip]) without interfering with button clicks.
class WindowDragArea extends StatelessWidget {
  const WindowDragArea({
    super.key,
    required this.child,
    this.onStartDrag,
    this.onDoubleClick,
  });

  final Widget child;

  /// Optional test hook overriding [WindowPreferencesService.startWindowDrag].
  final Future<bool> Function()? onStartDrag;

  /// Optional test hook overriding [WindowPreferencesService.titlebarDoubleClick].
  final Future<bool> Function()? onDoubleClick;

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.macOS) return child;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: (_) {
        final handler =
            onStartDrag ?? WindowPreferencesService.instance.startWindowDrag;
        unawaited(handler());
      },
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onDoubleTap: () {
                final handler =
                    onDoubleClick ??
                    WindowPreferencesService.instance.titlebarDoubleClick;
                unawaited(handler());
              },
            ),
          ),
          child,
        ],
      ),
    );
  }
}
