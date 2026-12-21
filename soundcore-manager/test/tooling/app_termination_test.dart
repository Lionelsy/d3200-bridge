import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source contracts for the termination wiring. Native AppKit behaviour and
/// `main()` itself are not reachable from a Dart test; these checks only prove
/// the files still contain the pieces the shutdown design depends on.
void main() {
  String read(String path) => File(path).readAsStringSync();

  /// Source text from [start] (inclusive) up to the next [end] marker.
  String slice(String source, String start, String end) {
    final begin = source.indexOf(start);
    expect(begin, isNonNegative, reason: 'missing "$start"');
    final stop = source.indexOf(end, begin + start.length);
    expect(stop, isNonNegative, reason: 'missing "$end" after "$start"');
    return source.substring(begin, stop);
  }

  test('closing the window follows hide-on-close and never inlines shutdown', () {
    final window = read('macos/Runner/MainFlutterWindow.swift');
    expect(window, contains('override func performClose'));
    expect(
      window,
      contains(
        'WindowPreferencePolicy.closeAction(for: preferencesStore.preferences)',
      ),
    );

    final close = slice(
      window,
      'override func performClose',
      '/// `soundcore/keychain`',
    );

    // Hide-to-menu-bar: never quit, never run the shutdown handshake.
    final hide = slice(close, 'case .hide:', 'case .quit:');
    expect(hide, contains('windowSession.markUserHidden()'));
    expect(hide, contains('orderOut(nil)'));
    expect(hide, isNot(contains('terminate')));
    expect(hide, isNot(contains('prepareForTermination')));

    // Close-to-quit: reuse the AppKit termination handshake so AppDelegate can
    // stop the take and disconnect BLE; never hide and never hard-exit.
    final quit = slice(close, 'case .quit:', '\n  }\n}');
    expect(quit, contains('NSApp.terminate(nil)'));
    expect(quit, isNot(contains('orderOut')));
    expect(quit, isNot(contains('exit(')));
  });

  test('Cmd+W closes the main window through the safe close policy', () {
    // Base.lproj is the English source; the Chinese titles live in the
    // zh-Hans strings file keyed by the xib ObjectIDs.
    final xib = read('macos/Runner/Base.lproj/MainMenu.xib');
    final windowMenu = slice(xib, 'title="Window"', '</menu>');
    expect(windowMenu, contains('title="Close"'));
    expect(windowMenu, contains('keyEquivalent="w"'));
    expect(windowMenu, contains('selector="closeMainWindow:"'));
    expect(windowMenu, contains('target="Voe-Tx-rLC"'));

    final closeItem = slice(xib, '<menuItem title="Close"', '</menuItem>');
    expect(
      closeItem,
      isNot(contains('keyEquivalentModifierMask')),
      reason: 'no explicit mask keeps the default Command modifier (⌘W)',
    );

    final zhStrings = read('macos/Runner/zh-Hans.lproj/MainMenu.strings');
    expect(zhStrings, contains('"Td7-aD-5lo.title" = "窗口";'));
    expect(zhStrings, contains('"W22-Cl-001.title" = "关闭窗口";'));

    // The xib targets the AppDelegate object, not the first responder.
    final delegateObject = slice(
      xib,
      '<customObject id="Voe-Tx-rLC"',
      '</customObject>',
    );
    expect(delegateObject, contains('customClass="AppDelegate"'));

    final delegate = read('macos/Runner/AppDelegate.swift');
    final close = slice(
      delegate,
      '@objc private func closeMainWindow',
      '@objc private func showMainWindow',
    );
    expect(close, contains('mainWindow?.performClose(sender)'));
    expect(close, isNot(contains('NSApp.terminate')));
    expect(close, isNot(contains('orderOut')));

    // The selector must be implemented by the class the menu item targets.
    // A private method on MenuBarController never answers an AppDelegate
    // target, so Cmd+W would silently do nothing.
    final appDelegateClass = slice(
      delegate,
      'class AppDelegate: FlutterAppDelegate {',
      '/// Owns the menu bar item',
    );
    expect(
      appDelegateClass,
      contains('func closeMainWindow'),
      reason: 'the Cmd+W selector must live on the xib target class',
    );
  });

  test('AppDelegate does not intercept window close', () {
    final delegate = read('macos/Runner/AppDelegate.swift');
    expect(delegate, isNot(contains('windowShouldClose')));
  });

  test('a repeat quit while cleanup is in flight never truncates it', () {
    final delegate = read('macos/Runner/AppDelegate.swift');
    // `.waiting` and `.replied` must not share a `.terminateNow` branch: a
    // second Cmd+Q during the first cleanup would kill 0x82 00 / disconnect.
    expect(delegate, isNot(contains('case .waiting, .replied')));

    final waiting = slice(delegate, 'case .waiting:', 'case .replied:');
    expect(waiting, contains('return .terminateLater'));
    expect(waiting, isNot(contains('return .terminateNow')));

    final replied = slice(delegate, 'case .replied:', 'case .idle:');
    expect(replied, contains('return .terminateNow'));
    expect(replied, isNot(contains('return .terminateLater')));
  });

  test('main.dart wires both shutdown entry points', () {
    final main = read('lib/main.dart');
    // The channel handler must return the cleanup future (not `true`).
    expect(
      main,
      contains(
        'return handleMenuBarShutdownCall(call, shutdown.handleShutdownCall);',
      ),
    );
    // Second line of defence. The native hook normally bypasses it.
    expect(main, contains('AppLifecycleListener('));
    expect(main, contains('onExitRequested:'));
    expect(main, contains('AppExitResponse.exit'));
  });
}
