import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Keeps [child] out of pointer hit testing while [blocking] is true and
/// leaves its semantics untouched.
///
/// [IgnorePointer] is not enough for a control that is merely invisible to the
/// pointer, such as a hover-revealed button: while it ignores pointers it also
/// blocks the pointer-related semantics actions of its subtree, which leaves
/// assistive technology on a button that can be read but not activated. The
/// shield only fails hit testing, so labels, the tap action and focusability
/// are the same whether the control is revealed or hidden.
class PointerShield extends SingleChildRenderObjectWidget {
  const PointerShield({
    super.key,
    required this.blocking,
    required super.child,
  });

  /// Whether pointer events skip [child].
  final bool blocking;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderPointerShield(blocking);
  }

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderPointerShield).blocking = blocking;
  }
}

class _RenderPointerShield extends RenderProxyBox {
  _RenderPointerShield(this.blocking);

  bool blocking;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    return !blocking && super.hitTest(result, position: position);
  }
}
