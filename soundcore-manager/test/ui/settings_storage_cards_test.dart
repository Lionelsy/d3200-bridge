import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

const _storageCardKey = 'settings-storage-group';
const _diagnosticsCardKey = 'settings-diagnostics-group';
const _directoryRow = 'settings-local-directory-row';
const _cleanupRow = 'settings-device-cleanup-row';
const _bridgeLogRowKey = 'settings-bridge-log-row';
const _bundleRow = 'settings-diagnostics-bundle-row';
const _rowKeys = <String>[
  _directoryRow,
  _cleanupRow,
  _bridgeLogRowKey,
  _bundleRow,
];

const _autoWavZhSubtitle = '开启后，新录音会额外保存一份 48 kHz WAV（约 5.76 MB/分钟），占用更多存储空间。';
const _retentionZhSubtitle =
    '由本 App 开始并正常结束的录音，在 Mac 本地副本校验完整后会自动从设备删除；'
    '设备按键开始、暂停过或断连过的录音会保留，Mac 副本和文字稿不受影响。';
const _localStorageZhSubtitle = '已导出的录音保存在本机；当新录音与旧录音编号重复时，被移出的旧文件会存放在隔离目录。';
const _cleanupZhSubtitle = '列出仍留在设备上的录音副本，重新校验后可逐条删除；Mac 本地副本会保留。';
const _monitorSleepZhSubtitle =
    '空闲时暂停后台音频监听，通常可让菜单栏的麦克风指示灯熄灭；极少数情况下开始录音会短暂延迟，等待监听恢复。下次音频桥接启动后生效。';
const _bridgeLogExistsZhSubtitle = '排查 soundcore Work 没有声音、音频桥接重启等问题';
const _bundleZhSubtitle = '导出已脱敏的诊断信息，便于排查音频、连接或转写问题。';

const _zhSubtitles = <String>[
  _retentionZhSubtitle,
  _autoWavZhSubtitle,
  _localStorageZhSubtitle,
  _cleanupZhSubtitle,
  _monitorSleepZhSubtitle,
  _bridgeLogExistsZhSubtitle,
  _bundleZhSubtitle,
];

const _zhButtonWidthsAt1x = <String, double>{
  'settings-open-exports-directory': 60,
  'settings-open-quarantine': 60,
  'settings-device-recheck': 47,
  'settings-bridge-log-copy': 125,
  'settings-bridge-log-open': 34,
  'settings-export-diagnostics': 47,
};

const _rowButtons = <String>[
  'settings-open-exports-directory',
  'settings-open-quarantine',
  'settings-device-recheck',
  'settings-bridge-log-copy',
  'settings-bridge-log-open',
  'settings-export-diagnostics',
];

late AppTestRoot _root;
late File _settingsFile;
late File _bridgeLogFile;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    _root = await installAppTestRoot('anker_storage_cards_');
    _settingsFile = await appTestSettingsFile();
    _bridgeLogFile = File('${_root.root.path}/bridge.log');
  });
  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });
  setUp(() async {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
    if (await _settingsFile.exists()) await _settingsFile.delete();
    await _bridgeLogFile.writeAsString(
      '[Bridge] ready\n',
    ); // both log buttons enabled
  });
  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  testWidgets('存储与诊断两张卡片：首次帧无前导分隔线、行顺序、统一 32 pt 分隔线、副标题次要色', (tester) async {
    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.zh,
      size: const Size(720, 3600),
    );

    // First frame: the monitor row has not loaded yet, so the second card
    // starts with the bridge-log row and no leading divider.
    expect(
      find.byKey(const ValueKey('settings-monitor-idle-sleep')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('settings-bridge-log-copy')),
      findsOneWidget,
    );
    final diagnostics = find.byKey(const ValueKey(_diagnosticsCardKey));
    final bridgeRow = find.byKey(const ValueKey(_bridgeLogRowKey));
    final firstFrameDivider = find.descendant(
      of: diagnostics,
      matching: find.byType(Divider),
    );
    expect(firstFrameDivider, findsOneWidget);
    expect(
      tester.getTopLeft(firstFrameDivider).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(bridgeRow).dy),
    );
    expect(
      tester.getTopLeft(bridgeRow).dy - tester.getTopLeft(diagnostics).dy,
      closeTo(AppSpacing.md, 0.5),
      reason: '首行位于卡片顶部 12 pt 内边距处，没有空出的前导分隔线',
    );

    await settleStorageDiagnostics(tester);

    expect(find.text('录音存储与保留'), findsOneWidget);
    expect(find.text('音频桥接与诊断'), findsOneWidget);
    for (final gone in const ['录音保留', '本地存储', '诊断']) {
      expect(find.text(gone), findsNothing, reason: '旧分组标题已移除：$gone');
    }
    expect(
      find.byKey(const ValueKey('settings-device-retention-group')),
      findsNothing,
    );

    final storage = find.byKey(const ValueKey(_storageCardKey));
    const storageRows = <String>[
      'settings-auto-delete',
      'settings-auto-wav',
      _directoryRow,
      _cleanupRow,
    ];
    final storageDividers = find.descendant(
      of: storage,
      matching: find.byType(Divider),
    );
    expect(storageDividers, findsNWidgets(3), reason: '存储卡片四行之间三条分隔线');
    for (final element in storageDividers.evaluate()) {
      final divider = find.byWidget(element.widget);
      expect(tester.widget<Divider>(divider).height, AppSpacing.xxl);
      expect(tester.getSize(divider).height, AppSpacing.xxl);
    }
    final storageRowFinders = [
      for (final key in storageRows) find.byKey(ValueKey(key)),
    ];
    for (var i = 0; i < storageRowFinders.length; i++) {
      expect(
        find.descendant(of: storage, matching: storageRowFinders[i]),
        findsOneWidget,
        reason: '${storageRows[i]} 在存储卡片内',
      );
      if (i > 0) {
        expect(
          tester.getTopLeft(storageRowFinders[i]).dy,
          greaterThan(tester.getTopLeft(storageRowFinders[i - 1]).dy),
          reason: '行顺序：${storageRows[i - 1]} → ${storageRows[i]}',
        );
      }
    }
    for (var i = 0; i < storageRowFinders.length - 1; i++) {
      final divider = find.byWidget(
        storageDividers.evaluate().elementAt(i).widget,
      );
      final center = tester.getRect(divider).center.dy;
      expect(
        center - tester.getBottomLeft(storageRowFinders[i]).dy,
        closeTo(AppSpacing.lg, 0.5),
        reason: '${storageRows[i]} 底到分隔线中心 16 pt',
      );
      expect(
        tester.getTopLeft(storageRowFinders[i + 1]).dy - center,
        closeTo(AppSpacing.lg, 0.5),
        reason: '分隔线中心到 ${storageRows[i + 1]} 16 pt',
      );
    }

    const diagnosticsRows = <String>[
      'settings-monitor-idle-sleep',
      _bridgeLogRowKey,
      _bundleRow,
    ];
    final diagnosticsDividers = find.descendant(
      of: diagnostics,
      matching: find.byType(Divider),
    );
    expect(diagnosticsDividers, findsNWidgets(2), reason: '第二张卡片三行之间两条分隔线');
    for (final element in diagnosticsDividers.evaluate()) {
      final divider = find.byWidget(element.widget);
      expect(tester.widget<Divider>(divider).height, AppSpacing.xxl);
      expect(tester.getSize(divider).height, AppSpacing.xxl);
    }
    final diagnosticsRowFinders = [
      for (final key in diagnosticsRows) find.byKey(ValueKey(key)),
    ];
    for (var i = 0; i < diagnosticsRowFinders.length; i++) {
      expect(
        find.descendant(of: diagnostics, matching: diagnosticsRowFinders[i]),
        findsOneWidget,
        reason: '${diagnosticsRows[i]} 在第二张卡片内',
      );
      if (i > 0) {
        expect(
          tester.getTopLeft(diagnosticsRowFinders[i]).dy,
          greaterThan(tester.getTopLeft(diagnosticsRowFinders[i - 1]).dy),
          reason: '行顺序：${diagnosticsRows[i - 1]} → ${diagnosticsRows[i]}',
        );
      }
    }
    for (var i = 0; i < diagnosticsRowFinders.length - 1; i++) {
      final divider = find.byWidget(
        diagnosticsDividers.evaluate().elementAt(i).widget,
      );
      final center = tester.getRect(divider).center.dy;
      expect(
        tester.getTopLeft(diagnosticsRowFinders[i + 1]).dy -
            tester.getBottomLeft(diagnosticsRowFinders[i]).dy,
        closeTo(AppSpacing.xxl, 0.5),
        reason: '${diagnosticsRows[i]} 底到 ${diagnosticsRows[i + 1]} 顶 32 pt',
      );
      expect(
        center - tester.getBottomLeft(diagnosticsRowFinders[i]).dy,
        closeTo(AppSpacing.lg, 0.5),
        reason: '${diagnosticsRows[i]} 底到分隔线中心 16 pt',
      );
      expect(
        tester.getTopLeft(diagnosticsRowFinders[i + 1]).dy - center,
        closeTo(AppSpacing.lg, 0.5),
        reason: '分隔线中心到 ${diagnosticsRows[i + 1]} 16 pt',
      );
    }

    for (final subtitle in _zhSubtitles) {
      final finder = find.text(subtitle);
      expect(finder, findsOneWidget, reason: subtitle);
      expect(
        tester.widget<Text>(finder).style?.color,
        AppColors.textSecondary,
        reason: '副标题使用次要色：$subtitle',
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('存储与诊断操作行 400/520/720/1180 × 1.0/2.0 × 中英：分支由测量宽度推出，几何不变量全绿', (
    tester,
  ) async {
    final c = SettingsControlsController();
    addTearDown(c.dispose);
    final stacked = <String, bool>{};
    final sizes = <String, Size>{};
    final tops = <String, double>{};

    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      final l = l10nFor(locale);
      for (final textScale in const [1.0, 2.0]) {
        for (final window in const [400.0, 520.0, 720.0, 1180.0]) {
          await pumpStorageDiagnostics(
            tester,
            locale: locale,
            size: Size(window, 3600),
            textScale: textScale,
            controller: c,
          );
          await settleStorageDiagnostics(tester);
          expect(tester.takeException(), isNull);

          final rows =
              <
                ({
                  String key,
                  String cardKey,
                  String title,
                  String subtitle,
                  List<String> actions,
                })
              >[
                (
                  key: _directoryRow,
                  cardKey: _storageCardKey,
                  title: l.settingsLocalStorageTitle,
                  subtitle: l.settingsLocalStorageSubtitle,
                  actions: const [
                    'settings-open-exports-directory',
                    'settings-open-quarantine',
                  ],
                ),
                (
                  key: _cleanupRow,
                  cardKey: _storageCardKey,
                  title: l.settingsDeviceCleanupTitle,
                  subtitle: l.settingsDeviceCleanupSubtitle,
                  actions: const ['settings-device-recheck'],
                ),
                (
                  key: _bridgeLogRowKey,
                  cardKey: _diagnosticsCardKey,
                  title: l.bridgeLogTitle,
                  subtitle: l.bridgeLogSubtitleExists,
                  actions: const [
                    'settings-bridge-log-copy',
                    'settings-bridge-log-open',
                  ],
                ),
                (
                  key: _bundleRow,
                  cardKey: _diagnosticsCardKey,
                  title: l.settingsDiagnosticsBundleTitle,
                  subtitle: l.settingsDiagnosticsBundleSubtitle,
                  actions: const ['settings-export-diagnostics'],
                ),
              ];

          for (final rowDef in rows) {
            final caseKey = '${locale.name}-$textScale-$window-${rowDef.key}';
            final row = find.byKey(ValueKey(rowDef.key));
            final card = find.byKey(ValueKey(rowDef.cardKey));
            expect(row, findsOneWidget, reason: caseKey);
            expect(
              find.descendant(of: card, matching: row),
              findsOneWidget,
              reason: '$caseKey 在所属卡片内',
            );
            final cardRect = tester.getRect(card);
            final rowW = tester.getSize(row).width;
            expect(
              rowW,
              closeTo(cardRect.width - 2 * AppSpacing.lg, 0.01),
              reason: '$caseKey 行宽 = 卡片内宽',
            );
            final subtitle = find.descendant(
              of: row,
              matching: find.text(rowDef.subtitle),
            );
            expect(subtitle, findsOneWidget, reason: caseKey);
            final title = find.descendant(
              of: row,
              matching: find.text(rowDef.title),
            );
            expect(title, findsOneWidget, reason: caseKey);
            final column = find
                .ancestor(of: subtitle, matching: find.byType(Column))
                .first;
            final buttons = [
              for (final key in rowDef.actions) find.byKey(ValueKey(key)),
            ];
            for (final button in buttons) {
              expect(button, findsOneWidget, reason: caseKey);
              expect(
                find.descendant(of: row, matching: button),
                findsOneWidget,
                reason: '$caseKey 按钮在行内',
              );
            }
            final buttonSizes = [for (final b in buttons) tester.getSize(b)];
            var actionsW = 0.0;
            for (var i = 0; i < buttonSizes.length; i++) {
              if (i > 0) actionsW += AppSpacing.xs;
              actionsW += buttonSizes[i].width;
            }
            final expectedStack =
                textScale * 14 > 18 || rowW < actionsW + AppSpacing.sm + 200;
            final first = buttons.first;
            final last = buttons.last;
            final actuallyStacked =
                tester.getTopLeft(first).dy >=
                tester.getBottomLeft(subtitle).dy - 0.01;
            expect(
              actuallyStacked,
              expectedStack,
              reason: '$caseKey 分支由测量宽度推出（行宽 $rowW，操作宽 $actionsW）',
            );
            stacked[caseKey] = actuallyStacked;

            for (var i = 0; i < buttons.length; i++) {
              final key = rowDef.actions[i];
              final size = buttonSizes[i];
              sizes['${locale.name}-$textScale-$window-$key'] = size;
              tops['${locale.name}-$textScale-$window-$key'] = tester
                  .getTopLeft(buttons[i])
                  .dy;
              final rect = tester.getRect(buttons[i]);
              expect(
                rect.left,
                greaterThanOrEqualTo(cardRect.left + AppSpacing.lg - 0.5),
                reason: '$caseKey $key 在卡片内左缘',
              );
              expect(
                rect.right,
                lessThanOrEqualTo(cardRect.right - AppSpacing.lg + 0.5),
                reason: '$caseKey $key 在卡片内右缘',
              );
              expect(
                size.height,
                greaterThanOrEqualTo(31.5),
                reason: '$caseKey $key 高度不低于 32 pt',
              );
              if (textScale == 1.0) {
                expect(
                  size.height,
                  closeTo(32, 0.5),
                  reason: '$caseKey $key 1.0× 高度 32',
                );
              } else {
                expect(
                  [
                    36.0,
                    72.0,
                    108.0,
                  ].any((allowed) => (size.height - allowed).abs() <= 0.5),
                  isTrue,
                  reason: '$caseKey $key 2.0× 高度 ${size.height} 在 36/72/108 中',
                );
              }
              expect(
                size.width,
                lessThanOrEqualTo(rowW + 0.01),
                reason: '$caseKey $key 宽度不超过行宽',
              );
            }
            expect(
              tester.getTopRight(row).dx - tester.getTopRight(last).dx,
              closeTo(0, 0.5),
              reason: '$caseKey 最后按钮右缘贴行右缘',
            );

            if (actuallyStacked) {
              expect(
                tester.getTopLeft(first).dy - tester.getBottomLeft(subtitle).dy,
                closeTo(AppSpacing.xs, 0.5),
                reason: '$caseKey 堆叠时操作距说明 4 pt',
              );
              expect(
                tester.getSize(column).width,
                closeTo(rowW, 0.5),
                reason: '$caseKey 堆叠时文本列占满行宽',
              );
            } else {
              expect(
                tester.getTopLeft(first).dy,
                closeTo(tester.getTopLeft(title).dy, 0.5),
                reason: '$caseKey 同排时操作与标题同顶',
              );
              expect(
                tester.getSize(column).width,
                greaterThanOrEqualTo(199.5),
                reason: '$caseKey 同排时文本列至少 200 pt',
              );
              expect(
                tester.getTopLeft(first).dx - tester.getTopRight(column).dx,
                closeTo(AppSpacing.sm, 0.5),
                reason: '$caseKey 同排时文本列到操作 8 pt',
              );
            }

            final wrap = tester.widget<Wrap>(
              find.ancestor(of: first, matching: find.byType(Wrap)).first,
            );
            expect(wrap.alignment, WrapAlignment.end, reason: caseKey);
            expect(wrap.spacing, AppSpacing.xs, reason: caseKey);
            expect(wrap.runSpacing, AppSpacing.sm, reason: caseKey);
          }
        }
      }
    }

    bool stackedAt(
      AppLocale locale,
      double scale,
      double window,
      String rowKey,
    ) => stacked['${locale.name}-$scale-$window-$rowKey']!;
    Size sizeAt(
      AppLocale locale,
      double scale,
      double window,
      String actionKey,
    ) => sizes['${locale.name}-$scale-$window-$actionKey']!;
    double topAt(
      AppLocale locale,
      double scale,
      double window,
      String actionKey,
    ) => tops['${locale.name}-$scale-$window-$actionKey']!;

    // zh 1.0×: 720 / 520 四行同排；400 目录与桥接日志堆叠，清理与诊断包同排。
    for (final window in const [720.0, 520.0]) {
      for (final rowKey in _rowKeys) {
        expect(
          stackedAt(AppLocale.zh, 1.0, window, rowKey),
          isFalse,
          reason: 'zh 1.0× $window $rowKey 同排',
        );
      }
    }
    expect(stackedAt(AppLocale.zh, 1.0, 400.0, _directoryRow), isTrue);
    expect(stackedAt(AppLocale.zh, 1.0, 400.0, _bridgeLogRowKey), isTrue);
    expect(stackedAt(AppLocale.zh, 1.0, 400.0, _cleanupRow), isFalse);
    expect(stackedAt(AppLocale.zh, 1.0, 400.0, _bundleRow), isFalse);

    // en 1.0×: 目录行 1180 同排（384+8+200 ≤ 628）；720 / 520 目录 + 桥接日志堆叠；
    // 400 再加清理行。
    expect(stackedAt(AppLocale.en, 1.0, 1180.0, _directoryRow), isFalse);
    expect(stackedAt(AppLocale.en, 1.0, 1180.0, _cleanupRow), isFalse);
    expect(stackedAt(AppLocale.en, 1.0, 1180.0, _bridgeLogRowKey), isFalse);
    expect(stackedAt(AppLocale.en, 1.0, 1180.0, _bundleRow), isFalse);
    for (final window in const [720.0, 520.0]) {
      expect(stackedAt(AppLocale.en, 1.0, window, _directoryRow), isTrue);
      expect(stackedAt(AppLocale.en, 1.0, window, _bridgeLogRowKey), isTrue);
      expect(stackedAt(AppLocale.en, 1.0, window, _cleanupRow), isFalse);
      expect(stackedAt(AppLocale.en, 1.0, window, _bundleRow), isFalse);
    }
    expect(stackedAt(AppLocale.en, 1.0, 400.0, _directoryRow), isTrue);
    expect(stackedAt(AppLocale.en, 1.0, 400.0, _bridgeLogRowKey), isTrue);
    expect(stackedAt(AppLocale.en, 1.0, 400.0, _cleanupRow), isTrue);
    expect(stackedAt(AppLocale.en, 1.0, 400.0, _bundleRow), isFalse);

    // 2.0×: 任意宽度四行全堆叠。
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      for (final window in const [400.0, 520.0, 720.0, 1180.0]) {
        for (final rowKey in _rowKeys) {
          expect(
            stackedAt(locale, 2.0, window, rowKey),
            isTrue,
            reason: '${locale.name} 2.0× $window $rowKey 堆叠',
          );
        }
      }
    }

    // en 2.0× 折行按钮高度：目录行第二颗 36/72/72，桥接日志第一颗 72。
    expect(
      sizeAt(AppLocale.en, 2.0, 720.0, 'settings-open-quarantine').height,
      closeTo(36, 0.5),
    );
    expect(
      sizeAt(AppLocale.en, 2.0, 520.0, 'settings-open-quarantine').height,
      closeTo(72, 0.5),
    );
    expect(
      sizeAt(AppLocale.en, 2.0, 400.0, 'settings-open-quarantine').height,
      closeTo(72, 0.5),
    );
    for (final window in const [720.0, 520.0, 400.0]) {
      expect(
        sizeAt(AppLocale.en, 2.0, window, 'settings-bridge-log-copy').height,
        closeTo(72, 0.5),
        reason: 'en 2.0× $window Copy last 50 lines 折行高度 72',
      );
    }
    // en 2.0× 1180：目录第二颗 450×36、桥接日志第一颗 476×36（各占一行）。
    final dirSecondWide = sizeAt(
      AppLocale.en,
      2.0,
      1180.0,
      'settings-open-quarantine',
    );
    expect(dirSecondWide.width, closeTo(450, 0.5));
    expect(dirSecondWide.height, closeTo(36, 0.5));
    final logFirstWide = sizeAt(
      AppLocale.en,
      2.0,
      1180.0,
      'settings-bridge-log-copy',
    );
    expect(logFirstWide.width, closeTo(476, 0.5));
    expect(logFirstWide.height, closeTo(36, 0.5));

    // zh 400 2.0×：目录两颗与桥接日志两颗各自同一行（112+4+112、242+4+60 ≤ 320）。
    expect(
      topAt(AppLocale.zh, 2.0, 400.0, 'settings-open-exports-directory'),
      closeTo(
        topAt(AppLocale.zh, 2.0, 400.0, 'settings-open-quarantine'),
        0.01,
      ),
    );
    expect(
      sizeAt(AppLocale.zh, 2.0, 400.0, 'settings-open-exports-directory').width,
      closeTo(112, 0.5),
    );
    expect(
      sizeAt(AppLocale.zh, 2.0, 400.0, 'settings-open-quarantine').width,
      closeTo(112, 0.5),
    );
    expect(
      topAt(AppLocale.zh, 2.0, 400.0, 'settings-bridge-log-copy'),
      closeTo(
        topAt(AppLocale.zh, 2.0, 400.0, 'settings-bridge-log-open'),
        0.01,
      ),
    );
    expect(
      sizeAt(AppLocale.zh, 2.0, 400.0, 'settings-bridge-log-copy').width,
      closeTo(242, 0.5),
    );
    expect(
      sizeAt(AppLocale.zh, 2.0, 400.0, 'settings-bridge-log-open').width,
      closeTo(60, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('1180 宽（行 628）中英四行同排；行内文本列与右缘精确', (tester) async {
    // ── zh 1.0×: all four rows inline with exact columns and right edge.
    final zh = l10nFor(AppLocale.zh);
    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.zh,
      size: const Size(1180, 3600),
    );
    await settleStorageDiagnostics(tester);
    expect(tester.takeException(), isNull);

    final zhRows =
        <
          ({
            String key,
            String cardKey,
            String title,
            String subtitle,
            List<String> actions,
            double columnWidth,
          })
        >[
          (
            key: _directoryRow,
            cardKey: _storageCardKey,
            title: zh.settingsLocalStorageTitle,
            subtitle: zh.settingsLocalStorageSubtitle,
            actions: const [
              'settings-open-exports-directory',
              'settings-open-quarantine',
            ],
            columnWidth: 496,
          ),
          (
            key: _cleanupRow,
            cardKey: _storageCardKey,
            title: zh.settingsDeviceCleanupTitle,
            subtitle: zh.settingsDeviceCleanupSubtitle,
            actions: const ['settings-device-recheck'],
            columnWidth: 573,
          ),
          (
            key: _bridgeLogRowKey,
            cardKey: _diagnosticsCardKey,
            title: zh.bridgeLogTitle,
            subtitle: zh.bridgeLogSubtitleExists,
            actions: const [
              'settings-bridge-log-copy',
              'settings-bridge-log-open',
            ],
            columnWidth: 457,
          ),
          (
            key: _bundleRow,
            cardKey: _diagnosticsCardKey,
            title: zh.settingsDiagnosticsBundleTitle,
            subtitle: zh.settingsDiagnosticsBundleSubtitle,
            actions: const ['settings-export-diagnostics'],
            columnWidth: 573,
          ),
        ];
    for (final rowDef in zhRows) {
      final row = find.byKey(ValueKey(rowDef.key));
      final card = find.byKey(ValueKey(rowDef.cardKey));
      final cardRect = tester.getRect(card);
      final subtitle = find.descendant(
        of: row,
        matching: find.text(rowDef.subtitle),
      );
      final column = find
          .ancestor(of: subtitle, matching: find.byType(Column))
          .first;
      final title = find.descendant(of: row, matching: find.text(rowDef.title));
      final buttons = [
        for (final key in rowDef.actions) find.byKey(ValueKey(key)),
      ];
      final first = buttons.first;
      final last = buttons.last;
      expect(
        tester.getTopLeft(first).dy,
        closeTo(tester.getTopLeft(title).dy, 0.5),
        reason: '${rowDef.key} 同排时操作与标题同顶',
      );
      expect(
        tester.getSize(column).width,
        closeTo(rowDef.columnWidth, 0.5),
        reason: '${rowDef.key} 文本列宽度',
      );
      expect(
        tester.getTopRight(last).dx,
        closeTo(cardRect.right - AppSpacing.lg, 0.5),
        reason: '${rowDef.key} 最后按钮右缘贴卡片内右缘',
      );
      for (var i = 0; i < buttons.length; i++) {
        final key = rowDef.actions[i];
        expect(
          tester.getSize(buttons[i]).width,
          closeTo(_zhButtonWidthsAt1x[key]!, 0.5),
          reason: '${rowDef.key} $key 宽度',
        );
        expect(
          tester.getSize(buttons[i]).height,
          closeTo(32, 0.5),
          reason: '${rowDef.key} $key 高度',
        );
      }
    }

    // ── en 1.0×: all four rows inline at row 628; the directory row keeps a
    // 236 pt text column.
    final en = l10nFor(AppLocale.en);
    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.en,
      size: const Size(1180, 3600),
    );
    await settleStorageDiagnostics(tester);
    expect(tester.takeException(), isNull);

    final dirRow = find.byKey(const ValueKey(_directoryRow));
    final dirCard = find.byKey(const ValueKey(_storageCardKey));
    final dirTitle = find.descendant(
      of: dirRow,
      matching: find.text(en.settingsLocalStorageTitle),
    );
    final dirSubtitle = find.descendant(
      of: dirRow,
      matching: find.text(en.settingsLocalStorageSubtitle),
    );
    final dirColumn = find
        .ancestor(of: dirSubtitle, matching: find.byType(Column))
        .first;
    final dirFirst = find.byKey(
      const ValueKey('settings-open-exports-directory'),
    );
    final dirSecond = find.byKey(const ValueKey('settings-open-quarantine'));
    expect(tester.getSize(dirRow).width, closeTo(628, 0.01));
    expect(
      tester.getTopLeft(dirFirst).dy,
      closeTo(tester.getTopLeft(dirTitle).dy, 0.5),
      reason: 'en 1.0× 目录行 628 ≥ 592，操作与标题同排',
    );
    expect(
      tester.getSize(dirColumn).width,
      closeTo(236, 0.5),
      reason: '$_directoryRow 文本列宽度',
    );
    expect(
      tester.getTopLeft(dirFirst).dx - tester.getTopRight(dirColumn).dx,
      closeTo(AppSpacing.sm, 0.5),
      reason: 'en 1.0× 目录行文本列到操作 8 pt',
    );
    expect(tester.getSize(dirFirst).width, closeTo(151, 0.5));
    expect(tester.getSize(dirFirst).height, closeTo(32, 0.5));
    expect(tester.getSize(dirSecond).width, closeTo(229, 0.5));
    expect(tester.getSize(dirSecond).height, closeTo(32, 0.5));
    expect(
      tester.getTopLeft(dirFirst).dy,
      closeTo(tester.getTopLeft(dirSecond).dy, 0.01),
      reason: 'en 1.0× 目录按钮同一行',
    );
    expect(
      tester.getTopRight(dirSecond).dx,
      closeTo(tester.getRect(dirCard).right - AppSpacing.lg, 0.5),
      reason: 'en 1.0× 目录按钮行右对齐',
    );

    final inlineRows =
        <
          ({
            String key,
            String title,
            String subtitle,
            String firstAction,
            double columnWidth,
          })
        >[
          (
            key: _cleanupRow,
            title: en.settingsDeviceCleanupTitle,
            subtitle: en.settingsDeviceCleanupSubtitle,
            firstAction: 'settings-device-recheck',
            columnWidth: 495,
          ),
          (
            key: _bridgeLogRowKey,
            title: en.bridgeLogTitle,
            subtitle: en.bridgeLogSubtitleExists,
            firstAction: 'settings-bridge-log-copy',
            columnWidth: 314,
          ),
          (
            key: _bundleRow,
            title: en.settingsDiagnosticsBundleTitle,
            subtitle: en.settingsDiagnosticsBundleSubtitle,
            firstAction: 'settings-export-diagnostics',
            columnWidth: 521,
          ),
        ];
    for (final rowDef in inlineRows) {
      final row = find.byKey(ValueKey(rowDef.key));
      final subtitle = find.descendant(
        of: row,
        matching: find.text(rowDef.subtitle),
      );
      final column = find
          .ancestor(of: subtitle, matching: find.byType(Column))
          .first;
      final title = find.descendant(of: row, matching: find.text(rowDef.title));
      final first = find.byKey(ValueKey(rowDef.firstAction));
      final columnWidth = tester.getSize(column).width;
      expect(
        columnWidth,
        closeTo(rowDef.columnWidth, 0.5),
        reason: '${rowDef.key} 文本列宽度',
      );
      expect(
        columnWidth,
        greaterThanOrEqualTo(199.5),
        reason: '${rowDef.key} 文本列不少于 200 pt',
      );
      expect(
        tester.getTopLeft(first).dy,
        closeTo(tester.getTopLeft(title).dy, 0.5),
        reason: '${rowDef.key} 同排时操作与标题同顶',
      );
    }

    // ── en 2.0×: everything stacks; the 1180 labels fit on one line.
    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.en,
      size: const Size(1180, 3600),
      textScale: 2.0,
    );
    await settleStorageDiagnostics(tester);
    expect(tester.takeException(), isNull);

    final widened = <({String key, String subtitle, String firstAction})>[
      (
        key: _directoryRow,
        subtitle: en.settingsLocalStorageSubtitle,
        firstAction: 'settings-open-exports-directory',
      ),
      (
        key: _cleanupRow,
        subtitle: en.settingsDeviceCleanupSubtitle,
        firstAction: 'settings-device-recheck',
      ),
      (
        key: _bridgeLogRowKey,
        subtitle: en.bridgeLogSubtitleExists,
        firstAction: 'settings-bridge-log-copy',
      ),
      (
        key: _bundleRow,
        subtitle: en.settingsDiagnosticsBundleSubtitle,
        firstAction: 'settings-export-diagnostics',
      ),
    ];
    for (final rowDef in widened) {
      final row = find.byKey(ValueKey(rowDef.key));
      final subtitle = find.descendant(
        of: row,
        matching: find.text(rowDef.subtitle),
      );
      final first = find.byKey(ValueKey(rowDef.firstAction));
      expect(
        tester.getTopLeft(first).dy - tester.getBottomLeft(subtitle).dy,
        closeTo(AppSpacing.xs, 0.5),
        reason: '${rowDef.key} 2.0× 堆叠',
      );
    }
    final dirSecondWide = find.byKey(
      const ValueKey('settings-open-quarantine'),
    );
    expect(tester.getSize(dirSecondWide).width, closeTo(450, 0.5));
    expect(tester.getSize(dirSecondWide).height, closeTo(36, 0.5));
    final logFirstWide = find.byKey(const ValueKey('settings-bridge-log-copy'));
    expect(tester.getSize(logFirstWide).width, closeTo(476, 0.5));
    expect(tester.getSize(logFirstWide).height, closeTo(36, 0.5));
  });

  testWidgets('两张卡片文案：无默认开关填充词与实现术语，新标题与关键句在渲染树中齐全（中英）', (tester) async {
    const bannedZh = <String>[
      '.opus',
      '.ogg',
      'ASR',
      'helper',
      '回读监听',
      '回读',
      '默认开启',
      '默认关闭',
      '默认开',
      '默认关',
    ];
    const bannedEn = <String>[
      '.opus',
      '.ogg',
      'asr',
      'helper',
      'readback',
      'default',
    ];

    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.zh,
      size: const Size(1180, 3600),
    );
    await settleStorageDiagnostics(tester);
    expect(tester.takeException(), isNull);
    final zhTexts = renderedTexts(tester);
    for (final text in zhTexts) {
      for (final banned in bannedZh) {
        expect(
          text,
          isNot(contains(banned)),
          reason: '中文卡片文案不得含 "$banned"：$text',
        );
      }
    }
    for (final title in const [
      '录音存储与保留',
      '音频桥接与诊断',
      '用完自动清理设备录音',
      '额外保存 WAV 副本',
      '本地录音目录',
      '清理设备残留录音',
      '空闲时暂停音频监听',
      '桥接日志',
      '故障诊断包',
      '打开目录',
      '隔离目录',
      '清理…',
      '导出…',
      '复制最近 50 行',
      '打开',
    ]) {
      expect(zhTexts, contains(title), reason: '中文标题/按钮缺失：$title');
    }
    for (final phrase in const [
      '48 kHz WAV',
      '约 5.76 MB/分钟',
      '等待监听恢复',
      '由本 App 开始并正常结束',
      'Mac 本地副本校验完整',
      '设备按键开始、暂停过或断连过的录音会保留',
      'Mac 副本和文字稿不受影响',
    ]) {
      expect(
        zhTexts.any((t) => t.contains(phrase)),
        isTrue,
        reason: '中文关键句缺失：$phrase',
      );
    }

    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.en,
      size: const Size(1180, 3600),
    );
    await settleStorageDiagnostics(tester);
    expect(tester.takeException(), isNull);
    final enTexts = renderedTexts(tester);
    for (final text in enTexts) {
      final lower = text.toLowerCase();
      for (final banned in bannedEn) {
        expect(
          lower,
          isNot(contains(banned)),
          reason: 'English card copy must not contain "$banned": $text',
        );
      }
    }
    for (final title in const [
      'Recording storage and retention',
      'Audio bridge and diagnostics',
      'Clean up device recordings after use',
      'Save an extra WAV copy',
      'Local recordings folder',
      'Clean up device copies',
      'Pause audio monitoring when idle',
      'Bridge log',
      'Diagnostics bundle',
      'Open folder',
      'Quarantine folder',
      'Clean up…',
      'Export…',
      'Copy last 50 lines',
      'Open',
    ]) {
      expect(
        enTexts,
        contains(title),
        reason: 'English title/button missing: $title',
      );
    }
    for (final phrase in const [
      'when an ID is reused',
      'Lists recordings still on the device',
      'Deletes only device copies this app started and ended normally once the Mac copy is verified; all others stay.',
      'Pauses audio monitoring when idle so the mic indicator turns off; starts may lag. Applies next bridge start.',
    ]) {
      expect(
        enTexts.any((t) => t.contains(phrase)),
        isTrue,
        reason: 'English phrase missing: $phrase',
      );
    }
    expect(
      enTexts.any((t) => t.contains('device copies still on the device')),
      isFalse,
      reason: '清理说明说的是设备上的录音，不重复 device copies',
    );
  });

  testWidgets('操作按钮宽度 oracle 与 370/371 行宽边界', (tester) async {
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      for (final textScale in const [1.0, 2.0]) {
        await pumpStorageDiagnostics(
          tester,
          locale: locale,
          size: const Size(1180, 3600),
          textScale: textScale,
        );
        await settleStorageDiagnostics(tester);
        expect(tester.takeException(), isNull);
        final rowCtx = tester.element(
          find.byKey(const ValueKey(_bridgeLogRowKey)),
        );
        for (final key in _rowButtons) {
          final button = find.byKey(ValueKey(key));
          expect(button, findsOneWidget);
          final label = tester
              .widget<Text>(
                find.descendant(of: button, matching: find.byType(Text)),
              )
              .data!;
          expect(
            tester.getSize(button).width,
            closeTo(settingsActionButtonWidth(rowCtx, label), 0.5),
            reason: '${locale.name} $textScale $key "$label" 测量宽度等于渲染宽度',
          );
        }
      }
    }

    // zh 1.0×, bridge-log row threshold 371 (125 + 4 + 34 + 8 + 200).
    final zh = l10nFor(AppLocale.zh);
    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.zh,
      size: const Size(450, 3000),
    );
    await settleStorageDiagnostics(tester);
    expect(tester.takeException(), isNull);
    final narrowRow = find.byKey(const ValueKey(_bridgeLogRowKey));
    final narrowCard = find.byKey(const ValueKey(_diagnosticsCardKey));
    expect(tester.getSize(narrowRow).width, closeTo(370, 0.01));
    final narrowSubtitle = find.descendant(
      of: narrowRow,
      matching: find.text(zh.bridgeLogSubtitleExists),
    );
    final narrowCopy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    final narrowOpen = find.byKey(const ValueKey('settings-bridge-log-open'));
    final narrowColumn = find
        .ancestor(of: narrowSubtitle, matching: find.byType(Column))
        .first;
    expect(
      tester.getTopLeft(narrowCopy).dy -
          tester.getBottomLeft(narrowSubtitle).dy,
      closeTo(AppSpacing.xs, 0.5),
      reason: '370 宽：操作堆叠在说明下方 4 pt',
    );
    expect(
      tester.getSize(narrowColumn).width,
      closeTo(370, 0.5),
      reason: '370 宽：文本列占满行宽',
    );
    expect(
      tester.getTopRight(narrowOpen).dx,
      closeTo(tester.getRect(narrowCard).right - AppSpacing.lg, 0.5),
      reason: '370 宽：最后按钮右缘贴卡片内右缘',
    );

    await pumpStorageDiagnostics(
      tester,
      locale: AppLocale.zh,
      size: const Size(451, 3000),
    );
    await settleStorageDiagnostics(tester);
    expect(tester.takeException(), isNull);
    final wideRow = find.byKey(const ValueKey(_bridgeLogRowKey));
    final wideCard = find.byKey(const ValueKey(_diagnosticsCardKey));
    expect(tester.getSize(wideRow).width, closeTo(371, 0.01));
    final wideSubtitle = find.descendant(
      of: wideRow,
      matching: find.text(zh.bridgeLogSubtitleExists),
    );
    final wideTitle = find.descendant(
      of: wideRow,
      matching: find.text(zh.bridgeLogTitle),
    );
    final wideCopy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    final wideOpen = find.byKey(const ValueKey('settings-bridge-log-open'));
    final wideColumn = find
        .ancestor(of: wideSubtitle, matching: find.byType(Column))
        .first;
    expect(
      tester.getTopLeft(wideCopy).dy,
      closeTo(tester.getTopLeft(wideTitle).dy, 0.5),
      reason: '371 宽：操作与标题同排',
    );
    expect(
      tester.getSize(wideColumn).width,
      closeTo(200, 0.5),
      reason: '371 宽：文本列恰好 200 pt',
    );
    expect(tester.getSize(wideColumn).width, greaterThanOrEqualTo(199.5));
    expect(
      tester.getTopLeft(wideCopy).dx - tester.getTopRight(wideColumn).dx,
      closeTo(AppSpacing.sm, 0.5),
      reason: '371 宽：文本列到操作 8 pt',
    );
    expect(
      tester.getTopRight(wideOpen).dx,
      closeTo(tester.getRect(wideCard).right - AppSpacing.lg, 0.5),
      reason: '371 宽：最后按钮右缘贴卡片内右缘',
    );
    expect(tester.getSize(wideCopy).width, closeTo(125, 0.5));
    expect(tester.getSize(wideOpen).width, closeTo(34, 0.5));

    // The measured width follows the button's text style (AppType.button,
    // 13 pt), not the ambient DefaultTextStyle: under a 26 pt ambient style
    // the same label still measures as the rendered row button.
    final renderedCopyWidth = tester.getSize(wideCopy).width;
    var ambientMeasuredWidth = -1.0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: DefaultTextStyle(
          style: AppType.body.copyWith(fontSize: 26),
          child: Builder(
            builder: (context) {
              ambientMeasuredWidth = settingsActionButtonWidth(
                context,
                zh.bridgeLogCopyTail,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    expect(
      ambientMeasuredWidth,
      closeTo(renderedCopyWidth, 0.5),
      reason: '测量只看按钮样式，不受环境 26 pt 文字样式影响',
    );
  });
}

AppLocalizations l10nFor(AppLocale locale) => lookupAppLocalizations(
  locale == AppLocale.en ? const Locale('en') : const Locale('zh'),
);

List<String> renderedTexts(WidgetTester tester) {
  final content = find.byKey(
    const ValueKey('settings-content-storageDiagnostics'),
  );
  return tester
      .widgetList<Text>(
        find.descendant(of: content, matching: find.byType(Text)),
      )
      .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
      .toList();
}

Future<void> settle(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('等待超时：$reason');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<SettingsControlsController> pumpStorageDiagnostics(
  WidgetTester tester, {
  required AppLocale locale,
  Size size = const Size(1180, 3600),
  double textScale = 1.0,
  SettingsControlsController? controller,
}) async {
  final c = controller ?? SettingsControlsController();
  if (controller == null) addTearDown(c.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(
      key: UniqueKey(),
      initialCategory: SettingsCategory.storageDiagnostics,
      bridgeLogFile: _bridgeLogFile,
    ),
    locale: locale,
    size: size,
    textScale: textScale,
    theme: AppTheme.light,
    controller: c,
  );
  return c;
}

Future<void> settleStorageDiagnostics(WidgetTester tester) => settle(
  tester,
  () =>
      find
          .byKey(const ValueKey('settings-monitor-idle-sleep'))
          .evaluate()
          .isNotEmpty &&
      find
          .byKey(const ValueKey('settings-bridge-log-copy'))
          .evaluate()
          .isNotEmpty,
  reason: '存储与诊断控件加载完成',
);
