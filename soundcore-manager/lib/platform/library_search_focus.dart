import 'package:flutter/foundation.dart';

/// Native menu `⌘F` → the active library tab's search field.
///
/// AppKit consumes the key equivalent before Flutter sees it, so
/// `MenuBarController` forwards the menu action over `soundcore/menubar`.
/// A counter rather than a boolean lets repeated commands re-focus the field
/// even while it already has focus.
abstract final class LibrarySearchFocus {
  LibrarySearchFocus._();

  static final ValueNotifier<int> requests = ValueNotifier<int>(0);

  static void request() => requests.value += 1;
}
