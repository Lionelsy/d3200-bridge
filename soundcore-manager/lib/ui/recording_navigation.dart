import 'package:material_ui/material_ui.dart';

import '../state/recording.dart';
import 'screens/recording_detail_screen.dart';

/// The shell owns navigation so recording shortcuts and row taps share a route.
class RecordingNavigation extends InheritedWidget {
  const RecordingNavigation({
    super.key,
    required this.onOpen,
    this.tabIndex = 0,
    this.selectedReference,
    this.onSelect,
    required super.child,
  });

  final ValueChanged<RecordingReference> onOpen;
  final int tabIndex;

  /// Wide/medium workbench state owned by the shell and handed to Home.
  final RecordingReference? selectedReference;
  final ValueChanged<RecordingReference>? onSelect;

  static void open(BuildContext context, RecordingReference reference) {
    final navigation = context
        .dependOnInheritedWidgetOfExactType<RecordingNavigation>();
    if (navigation != null) {
      navigation.onOpen(reference);
    } else {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => RecordingDetailScreen(reference: reference),
        ),
      );
    }
  }

  @override
  bool updateShouldNotify(RecordingNavigation oldWidget) =>
      onOpen != oldWidget.onOpen ||
      tabIndex != oldWidget.tabIndex ||
      selectedReference != oldWidget.selectedReference ||
      onSelect != oldWidget.onSelect;
}
