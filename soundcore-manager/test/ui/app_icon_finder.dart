import 'package:anker_recorder/ui/widgets/app_icons.dart';
import 'package:flutter_test/flutter_test.dart';

export 'package:anker_recorder/ui/widgets/app_icons.dart';

Finder appIcon(AppGlyph glyph) => find.byWidgetPredicate(
  (widget) => widget is AppIcon && widget.icon == glyph,
  description: 'AppIcon($glyph)',
);
