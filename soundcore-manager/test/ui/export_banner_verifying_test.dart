// The library export banner while a completed Wi-Fi transfer is still being
// verified, contrasted with the verified success and partial results, in light
// and dark themes.
//
// While verification is pending the banner shows the accent colour with an
// hourglass icon, never the mint completion check, and lists neither saved
// paths, an error line nor a network row. Once verified, an all-saved result
// keeps the mint check and the saved paths, while a partial result shows the
// partial title with an amber warning.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zh = lookupAppLocalizations(const Locale('zh'));
  const bannerKey = ValueKey('files-export-banner');
  const savedPathsKey = ValueKey('files-export-saved-paths');
  const networkKey = ValueKey('files-export-network-status');

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller,
    ThemeData theme,
  ) async {
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: AppLocale.zh,
      size: const Size(800, 900),
      theme: theme,
      controller: controller,
    );
  }

  final themes = <(ThemeData, AppThemeColors, String)>[
    (AppTheme.light, AppThemeColors.light, 'light'),
    (AppTheme.dark, AppThemeColors.dark, 'dark'),
  ];

  for (final (theme, colors, themeName) in themes) {
    testWidgets(
      'export banner shows an accent hourglass, never the mint check, while verification is pending in $themeName',
      (tester) async {
        final c = RecorderController(loadPersistedState: false);
        addTearDown(c.dispose);
        // The snapshot also carries a stale error line, a network stage and a
        // raw saved list: none of them may surface before verification ends.
        c.exportProgress = ExportProgress(
          phase: ExportPhase.done,
          message: '导出完成但没有完整文件',
          savedPaths: const ['/tmp/a.opus'],
          error: '未通过完整性校验，请重新导出。',
          autoJoinStage: WifiAutoJoinStage.restored,
        );

        await pumpFiles(tester, c, theme);

        final banner = find.byKey(bannerKey);
        expect(banner, findsOneWidget);
        expect(find.text(zh.libraryVerifyingIntegrity), findsOneWidget);
        final hourglass = find.byIcon(Icons.hourglass_top_rounded);
        expect(hourglass, findsOneWidget);
        expect(tester.widget<Icon>(hourglass).color, colors.accent);
        expect(tester.widget<Icon>(hourglass).color, isNot(colors.mint));
        expect(find.byIcon(Icons.check_circle_outline_rounded), findsNothing);
        expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
        expect(find.byKey(savedPathsKey), findsNothing);
        expect(find.textContaining('a.opus'), findsNothing);
        // No error-styled line, no network row and no raw completion message
        // while verifying, although the snapshot carries all three.
        expect(find.text(zh.wifiSheetNetworkRestored), findsNothing);
        expect(find.text('未通过完整性校验，请重新导出。'), findsNothing);
        expect(
          find.descendant(of: banner, matching: find.text('导出完成但没有完整文件')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: banner,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Text &&
                  (widget.style?.color == colors.coral ||
                      widget.style?.color == colors.coralText),
            ),
          ),
          findsNothing,
        );
        expect(find.byKey(networkKey), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'export banner keeps the mint check and saved paths for a verified success in $themeName',
      (tester) async {
        final c = RecorderController(loadPersistedState: false);
        addTearDown(c.dispose);
        c.exportProgress = ExportProgress(
          phase: ExportPhase.done,
          message: '已导出 1 个完整文件',
        );
        c.wifiExportVerified = true;
        c.wifiExportSavedPaths = const ['/tmp/a.opus'];

        await pumpFiles(tester, c, theme);

        expect(find.byKey(bannerKey), findsOneWidget);
        expect(find.text('已导出 1 个完整文件'), findsOneWidget);
        final check = find.byIcon(Icons.check_circle_outline_rounded);
        expect(check, findsOneWidget);
        expect(tester.widget<Icon>(check).color, colors.mint);
        expect(tester.widget<Icon>(check).color, colors.success);
        expect(find.byKey(savedPathsKey), findsOneWidget);
        expect(find.text(zh.libraryVerifyingIntegrity), findsNothing);
        expect(find.byIcon(Icons.hourglass_top_rounded), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'export banner shows the partial title with an amber warning for a verified partial result in $themeName',
      (tester) async {
        final c = RecorderController(loadPersistedState: false);
        addTearDown(c.dispose);
        c.exportProgress = ExportProgress(
          phase: ExportPhase.done,
          message: '',
          error: '未通过完整性校验，请重新导出。',
          autoJoinStage: WifiAutoJoinStage.restored,
        );
        c.wifiExportVerified = true;
        c.wifiExportSavedPaths = const ['/tmp/a.opus'];
        c.wifiExportFileOutcomes = const [
          WifiExportFileOutcome(
            fileName: 'b.opus',
            status: WifiExportFileStatus.integrityFailed,
          ),
        ];
        c.wifiExportRejectedPaths = const ['b.opus'];

        await pumpFiles(tester, c, theme);

        final banner = find.byKey(bannerKey);
        expect(banner, findsOneWidget);
        expect(find.text(zh.wifiResultTitlePartial), findsOneWidget);
        final warning = find.byIcon(Icons.warning_amber_rounded);
        expect(warning, findsOneWidget);
        expect(tester.widget<Icon>(warning).color, colors.warning);
        expect(find.byIcon(Icons.check_circle_outline_rounded), findsNothing);
        expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
        expect(find.byIcon(Icons.hourglass_top_rounded), findsNothing);
        expect(find.byKey(savedPathsKey), findsOneWidget);
        expect(
          find.descendant(of: banner, matching: find.text('未通过完整性校验，请重新导出。')),
          findsOneWidget,
        );
        expect(find.byKey(networkKey), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
