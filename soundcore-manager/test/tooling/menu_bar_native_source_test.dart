import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final native = File('macos/Runner/AppDelegate.swift').readAsStringSync();
  final snapshotDart =
      File('lib/state/menu_bar_snapshot.dart').readAsStringSync();
  final mainDart = File('lib/main.dart').readAsStringSync();
  final localizationDart =
      File('lib/l10n/menu_bar_localization.dart').readAsStringSync();

  String slice(String source, String start, String end) {
    final from = source.indexOf(start);
    if (from < 0) {
      throw StateError('missing anchor: $start');
    }
    final to = source.indexOf(end, from + start.length);
    if (to < 0) {
      throw StateError('missing end anchor: $end');
    }
    return source.substring(from, to);
  }

  List<String> quotedKeys(String source) =>
      RegExp(r"'([A-Za-z][A-Za-z0-9]*)':")
          .allMatches(source)
          .map((m) => m.group(1)!)
          .toList();

  test('native SnapshotKey literals match the Dart 25+4 snapshot contract', () {
    final swiftBlock = slice(native, 'private enum SnapshotKey {', '\n  }\n');
    final swiftKeys = RegExp(r'static let \w+ = "([^"]+)"')
        .allMatches(swiftBlock)
        .map((m) => m.group(1)!)
        .toList();

    final deviceKeys = quotedKeys(
      slice(
        snapshotDart,
        'class MenuBarDevice {',
        'class MenuBarSnapshot {',
      ),
    );
    final snapshotKeys = quotedKeys(
      slice(
        snapshotDart,
        'class MenuBarSnapshot {',
        'static MenuBarSnapshot fromController',
      ),
    );

    expect(deviceKeys, hasLength(4), reason: 'MenuBarDevice.toJson keys');
    expect(snapshotKeys, hasLength(25), reason: 'MenuBarSnapshot.toJson keys');
    expect(swiftKeys, hasLength(29));
    expect(swiftKeys.toSet(), {...deviceKeys, ...snapshotKeys});
  });

  test('Dart and native agree on the menubar channel and methods', () {
    expect(native, contains('name: "soundcore/menubar"'));
    expect(mainDart, contains("'soundcore/menubar'"));
    expect(localizationDart, contains("'soundcore/menubar'"));
    expect(
      localizationDart,
      contains("static const String method = 'updateLocalization';"),
    );
    expect(native, contains('call.method == "updateSnapshot"'));
    expect(native, contains('call.method == "updateLocalization"'));
    expect(native, contains('FlutterMethodNotImplemented'));

    for (final method in <String>[
      'updateSnapshot',
      'resumeRecording',
      'disconnectDevice',
      'connectDevice',
      'startScan',
      'stopScan',
      'bindDevice',
      'unbindDevice',
      'updateLocalization',
      'updateThemeMode',
      'updateLiveLevel',
      'openSettings',
    ]) {
      expect(native, contains('"$method"'), reason: 'native lacks $method');
      final dartSource = method == 'updateLocalization'
          ? localizationDart
          : mainDart;
      expect(dartSource, contains("'$method'"), reason: 'Dart lacks $method');
    }

    for (final invocation in <String>[
      'channel.invokeMethod("startRecording"',
      'channel.invokeMethod("pauseRecording"',
      'channel.invokeMethod("stopRecording"',
      'channel.invokeMethod("prepareForTermination"',
      'invokeMethod("setAudioProfile"',
      'invoke("openSettings"',
    ]) {
      expect(native, contains(invocation));
    }
  });

  test('the removed Cmd-F forwarding does not come back', () {
    for (final needle in const <String>[
      'installFindMenuItem',
      'scheduleFindMenuItemInstall',
      'findMenuRetryTimer',
      'focusLibrarySearch',
    ]) {
      expect(native, isNot(contains(needle)));
      expect(mainDart, isNot(contains(needle)));
    }
    expect(File('lib/platform/library_search_focus.dart').existsSync(), isFalse);
  });

  test('popover level updates stay out of the popover body observation', () {
    final popover =
        File('macos/Runner/MenuBar/MenuBarPopover.swift').readAsStringSync();

    int count(String needle) =>
        RegExp(RegExp.escape(needle)).allMatches(popover).length;

    expect(
      count('@ObservedObject var history: MenuBarLevelHistory'),
      1,
      reason: 'only the level bars subview observes the level history',
    );

    final viewStart = popover.indexOf('struct MenuBarPopoverView: View {');
    expect(viewStart, greaterThanOrEqualTo(0));
    final view = popover.substring(viewStart);
    expect(view, contains('let levelHistory: MenuBarLevelHistory'));
    expect(view, isNot(contains('@ObservedObject var levelHistory')));

    final declaration = popover.indexOf('func updateLiveLevel(rmsDb: Double)');
    expect(declaration, greaterThanOrEqualTo(0));
    final lines = popover.substring(declaration).split('\n');
    final nextMember = RegExp(
      r'^  (?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)?'
      r'(?:(?:private|fileprivate|internal|public|open|static|final|override|mutating)\s+)*'
      r'(?:func|var|let|init|deinit|subscript|typealias|enum|struct|class)\b',
    );
    final body = <String>[lines.first];
    for (final line in lines.skip(1)) {
      if (nextMember.hasMatch(line)) break;
      body.add(line);
    }
    final updateLiveLevel = body.join('\n');
    expect(updateLiveLevel, isNot(contains('updateContentSize')));
    expect(updateLiveLevel, isNot(contains('apply(')));
  });
}
