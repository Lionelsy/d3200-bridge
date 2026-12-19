// The settings 「桥接日志」 row must not freeze its two actions on the single
// file-existence snapshot taken when the row is built.
//
// The row reads the bridge's real per-user log through
// `BridgeService.instance.logFile`; the service's only test seam replaces the
// file on a `forTesting()` instance, and the page always uses the singleton.
// The structural scan below pins the shape shared by both accepted fixes:
//
//  * rebuild the row when `BridgeService.instance.health` changes, so the
//    existence check runs again after the helper reports; or
//  * keep both actions enabled and probe the file inside the tap handler,
//    showing a clear message while the log is still missing.
//
// Rejected: `onPressed: exists ? ... : null` where `exists` is a one-shot
// `existsSync()` result that no later signal can refresh.
//
// `SettingsScreen` carries optional test seams (`bridgeLogFile`,
// `bridgeHealth`) that default to the singleton, so the「log appears later」
// edge is also covered behaviourally against an isolated temporary file
// instead of the developer's real log.

import 'dart:io';

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

const _settingsPath = 'lib/ui/screens/settings_screen.dart';

/// Reads the settings screen library: the parent file plus every part in
/// `lib/ui/screens/settings_screen/`, joined in deterministic order (parent
/// first, then parts sorted by path).
String _source() {
  final parts = Directory('lib/ui/screens/settings_screen')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    _settingsPath,
    ...parts.map((file) => file.path),
  ].map((path) => File(path).readAsStringSync()).join('\n');
}

/// The `_BridgeLogRow` class body, up to the next top-level class.
String _bridgeLogRow(String source) {
  final start = source.indexOf('class _BridgeLogRow');
  expect(start, isNonNegative, reason: 'the bridge log row must exist');
  final end = source.indexOf('\nclass ', start + 1);
  expect(end, greaterThan(start), reason: 'the row must be a top-level class');
  return source.substring(start, end);
}

/// Local variables holding a one-shot `existsSync()` result.
Set<String> _snapshotNames(String row) {
  final matches = RegExp(
    r'(?:final|var)\s+(\w+)\s*=\s*[^;\n]*existsSync\(\)',
  ).allMatches(row);
  return {for (final match in matches) match.group(1)!};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);
  test('桥接日志行不得用一次性的构建期存在性检查永久禁用操作', () {
    final source = _source();
    final row = _bridgeLogRow(source);

    // Sanity: the scan is looking at the real row, not an empty slice.
    expect(row, contains("ValueKey('settings-bridge-log-copy')"));
    expect(row, contains("ValueKey('settings-bridge-log-open')"));
    expect(row, contains('BridgeService.instance.logFile'));

    // A rebuild driven by the helper's reported health re-runs the check.
    // The builder may live inside the row or wrap it from the settings page,
    // so the whole file is scanned for the health listenable.
    final listensToHealth = source.contains('BridgeService.instance.health');

    // An `onPressed` ternary keyed on a build-time snapshot has no way to
    // recover once the file appears, unless the row rebuilds on health.
    final gatedBySnapshot = <String>[
      for (final name in _snapshotNames(row))
        if (RegExp('onPressed:\\s*${RegExp.escape(name)}\\s*\\?').hasMatch(row))
          name,
    ];
    final inlineSnapshot = RegExp(
      r'onPressed:\s*[^,\n]*existsSync\(\)[^,\n]*\?',
    ).hasMatch(row);

    expect(
      listensToHealth || (gatedBySnapshot.isEmpty && !inlineSnapshot),
      isTrue,
      reason:
          '桥接日志行的两个按钮不能只由挂载时的一次 existsSync() 结果决定是否可用：'
          '要么随 BridgeService.instance.health 重建，要么保持可点击并在点击时'
          '实时检测日志文件',
    );
  });

  testWidgets('桥接日志行在日志出现并报告健康状态后恢复可用', (tester) async {
    final dir = Directory.systemTemp.createTempSync('bridge_log_row_test_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final logFile = File(p.join(dir.path, 'soundcore-bridge.log'));
    final health = ValueNotifier<BridgeHealth>(const BridgeHealth.starting());
    addTearDown(health.dispose);
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);

    tester.view.physicalSize = const Size(720, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          home: SettingsScreen(bridgeLogFile: logFile, bridgeHealth: health),
        ),
      ),
    );
    await tester.pump();

    await tester.ensureVisible(
      find.byKey(const ValueKey('settings-diagnostics-group')),
    );
    await tester.pump();

    final copy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    final open = find.byKey(const ValueKey('settings-bridge-log-open'));
    expect(copy, findsOneWidget);
    expect(open, findsOneWidget);
    // First frame: the helper has not written anything yet.
    expect(tester.widget<TextButton>(copy).onPressed, isNull);
    expect(tester.widget<TextButton>(open).onPressed, isNull);
    expect(find.text('还没有日志；桥接启动后会生成'), findsOneWidget);

    // The helper creates the log and reports health. The same row element must
    // re-run the existence check instead of staying disabled forever.
    logFile.writeAsStringSync('[Bridge] starting helper\n');
    health.value = const BridgeHealth.ready();
    await tester.pump();

    expect(tester.widget<TextButton>(copy).onPressed, isNotNull);
    expect(tester.widget<TextButton>(open).onPressed, isNotNull);
    expect(find.text('用于诊断 soundcore Work 无声、helper 重启等问题'), findsOneWidget);
    expect(find.text('还没有日志；桥接启动后会生成'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
