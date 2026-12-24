import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_locale_binding.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

const ValueKey<String> _localeRowKey = ValueKey('settings-app-locale');
const ValueKey<String> _systemOptionKey = ValueKey(
  'settings-app-locale-system',
);
const ValueKey<String> _zhOptionKey = ValueKey('settings-app-locale-zh');
const ValueKey<String> _enOptionKey = ValueKey('settings-app-locale-en');

const String _zhSubtitle = '「跟随系统」使用 macOS 的首选语言。';
const String _enSubtitle =
    '“Follow system” uses your macOS preferred languages.';

late AppTestRoot _root;
late File _settingsFile;
late File _bridgeLogFile;

Future<void> _deleteSettingsArtifacts() async {
  for (final path in <String>[
    _settingsFile.path,
    '${_settingsFile.path}.tmp',
    '${_settingsFile.path}.legacy.bak',
    '${_settingsFile.path}.corrupt.bak',
  ]) {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }
}

Future<Map<String, dynamic>> _readSettings(WidgetTester tester) async {
  final raw = await tester.runAsync(() async {
    final type = await FileSystemEntity.type(
      _settingsFile.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file) return <String, dynamic>{};
    return jsonDecode(await _settingsFile.readAsString())
        as Map<String, dynamic>;
  });
  return raw ?? <String, dynamic>{};
}

Future<void> _settle(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<void> _settleControls(WidgetTester tester) async {
  await _settle(
    tester,
    () =>
        find
            .byKey(const ValueKey('settings-notify-master'))
            .evaluate()
            .isNotEmpty &&
        find
            .byKey(const ValueKey('settings-monitor-idle-sleep'))
            .evaluate()
            .isNotEmpty &&
        find.text('正在读取服务配置…').evaluate().isEmpty,
    reason: '设置页异步加载完成',
  );
}

SettingsControlsController _newController() {
  final c = SettingsControlsController();
  addTearDown(c.dispose);
  return c;
}

Future<RecorderController> _pumpBoundSettings(
  WidgetTester tester, {
  Size size = const Size(720, 4200),
}) async {
  final c = _newController();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: c,
      child: AppLocaleBinding(
        builder: (context, locale) => MaterialApp(
          theme: AppTheme.light,
          locale: locale,
          supportedLocales: AppL10n.supportedLocales,
          localizationsDelegates: AppL10n.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(1)),
            child: child!,
          ),
          home: SettingsScreen(key: UniqueKey(), bridgeLogFile: _bridgeLogFile),
        ),
      ),
    ),
  );
  await tester.pump();
  await _settleControls(tester);
  return c;
}

Finder _rowChild(Finder matching) =>
    find.descendant(of: find.byKey(_localeRowKey), matching: matching);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_language_');
    _settingsFile = _root.settingsFile;
    _bridgeLogFile = File('${_root.root.path}/bridge.log');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    AppL10n.apply(const Locale('zh'));
    AppSettingsStore.debugFileOverride = _settingsFile;
    await _deleteSettingsArtifacts();
    await _settingsFile.parent.create(recursive: true);
    if (await _bridgeLogFile.exists()) await _bridgeLogFile.delete();
  });

  tearDown(() async {
    AppL10n.apply(const Locale('zh'));
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  testWidgets('语言行渲染标题、副标题，弹窗提供三个本地化选项', (tester) async {
    final c = await _pumpBoundSettings(tester);

    expect(find.byKey(_localeRowKey), findsOneWidget);
    expect(find.text('语言 / Language'), findsOneWidget);
    expect(find.text(_zhSubtitle), findsOneWidget);
    expect(c.appLocale, AppLocale.system);
    expect(_rowChild(find.text('跟随系统')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('settings-general-group')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(_localeRowKey));
    await tester.pumpAndSettle();

    expect(find.byKey(_systemOptionKey), findsOneWidget);
    expect(find.byKey(_zhOptionKey), findsOneWidget);
    expect(find.byKey(_enOptionKey), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(_systemOptionKey),
        matching: find.text('跟随系统'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_zhOptionKey),
        matching: find.text('简体中文'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_enOptionKey),
        matching: find.text('English'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择 English 立即切换界面并持久化 appLocale', (tester) async {
    // The local-engine cards lengthen the ASR group, so use a tall viewport
    // to keep the trailing 「启动与窗口」 switches laid out in English too.
    final c = await _pumpBoundSettings(
      tester,
      size: const Size(720, 5600),
    );
    try {
      expect(AppL10n.locale, const Locale('zh'));
      expect(find.text(_zhSubtitle), findsOneWidget);

      await tester.tap(find.byKey(_localeRowKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(_enOptionKey));
      await tester.pump();

      // The preference lands in memory before the save completes; the row
      // stays usable and nothing throws while the write is in flight.
      expect(c.appLocale, AppLocale.en);
      expect(tester.takeException(), isNull);

      await _settle(
        tester,
        () =>
            c.appLocale == AppLocale.en &&
            AppL10n.locale == const Locale('en') &&
            find.text(_enSubtitle).evaluate().isNotEmpty,
        reason: '界面切换到英文',
      );
      await settleSettingsWrites(tester);

      expect(AppL10n.locale, const Locale('en'));
      expect(AppL10n.current.settingsLanguageSystem, 'Follow system');
      expect(find.text(_enSubtitle), findsOneWidget);
      expect(find.text(_zhSubtitle), findsNothing);
      expect(_rowChild(find.text('English')), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing, reason: '成功不弹失败提示');
      expect(
        find.byType(AppSwitch),
        findsNWidgets(15),
        reason: '语言行不是开关，离线默认关闭 ASR，开关数量为 15',
      );

      final json = await _readSettings(tester);
      expect(json['appLocale'], 'en');
      expect(json['autoRealtime'], isTrue);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets('保存失败时回滚语言偏好并显示保存失败提示', (tester) async {
    final c = _newController();
    await pumpLocalized(
      tester,
      SettingsScreen(key: UniqueKey(), bridgeLogFile: _bridgeLogFile),
      locale: AppLocale.zh,
      size: const Size(720, 4200),
      theme: AppTheme.light,
      controller: c,
    );
    try {
      expect(find.text(_zhSubtitle), findsOneWidget);

      // A missing parent makes the strict save throw, exactly like a full disk
      // or a revoked container.
      AppSettingsStore.debugFileOverride = File(
        '${_root.root.path}/missing-dir/app_settings.json',
      );

      await tester.tap(find.byKey(_localeRowKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(_enOptionKey));
      await tester.pump();

      // Optimistic assignment is visible before the write fails.
      expect(c.appLocale, AppLocale.en);
      expect(tester.takeException(), isNull);

      await _settle(
        tester,
        () => find.byType(SnackBar).evaluate().isNotEmpty,
        reason: '保存失败提示',
      );

      expect(c.appLocale, AppLocale.system, reason: '保存失败必须回滚内存值');
      expect(AppL10n.locale, const Locale('zh'));
      expect(_rowChild(find.text('跟随系统')), findsOneWidget);
      expect(_rowChild(find.text(_enSubtitle)), findsNothing);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.textContaining('保存失败'),
        ),
        findsOneWidget,
      );
      expect(find.text('已保存'), findsNothing);
      final missingExists = await tester.runAsync(
        () => File('${_root.root.path}/missing-dir/app_settings.json').exists(),
      );
      expect(missingExists, isFalse);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      AppSettingsStore.debugFileOverride = _settingsFile;
      await settleAndReanchorSettingsWrites(tester);
    }
  });
}
