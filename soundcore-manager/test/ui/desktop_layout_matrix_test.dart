import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

const _path = '/tmp/1783917052_review.opus';

/// Keep the real shell, responsive breakpoints and nested navigation. Supply
/// a saved transcript and local model configuration without operating hardware.
class _DesktopController extends SettingsControlsController {
  _DesktopController() {
    connected = true;
    exportedPaths = [_path];
    files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 1600)];
    profilesDocument = AsrProfilesDocument(
      activeProfileId: AsrLocalEngineOptions.profileId,
      profiles: [
        AsrProfile(
          id: AsrLocalEngineOptions.profileId,
          provider: AsrProviderIds.inference,
          label: 'Qwen3-ASR',
          options: const {
            AsrLocalEngineOptions.optionEngine:
                AsrLocalEngineOptions.enginePcm2text,
            AsrLocalEngineOptions.optionModelId:
                TranscriptionModelCatalog.defaultModelId,
          },
        ),
      ],
    );
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  RecordingViewData recordingView(RecordingReference reference) {
    if (reference.fileId != 1783917052) return super.recordingView(reference);
    final text =
        'Meeting notes · D3200 Bridge ${AppL10n.current.settingsSectionAudioProfile}';
    return RecordingViewData(
      reference: reference,
      path: _path,
      title: '2026/12/29 10:45',
      text: text,
      segments: [
        TranscriptSegment(startMs: 3600000, endMs: 3601000, text: text),
      ],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    // Warm the dictionary once under the isolated test root, before entering
    // the fake clock. No real-time sleeps are needed to show the ASR form.
    await HotwordStore.ensureLoaded();
  });
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  for (final size in const [
    Size(480, 400),
    Size(720, 560),
    Size(1024, 768),
    Size(1440, 900),
  ]) {
    for (final locale in AppL10n.supportedLocales) {
      for (final brightness in Brightness.values) {
        for (final scale in [1.0, 1.3, 2.0]) {
          testWidgets(
            'Workbench and settings ${size.width.toInt()}x${size.height.toInt()} '
            '${locale.languageCode} ${brightness.name} ${scale}x',
            (tester) async {
              tester.view.physicalSize = size;
              tester.view.devicePixelRatio = 1;
              addTearDown(tester.view.resetPhysicalSize);
              addTearDown(tester.view.resetDevicePixelRatio);
              final saved = AppL10n.locale;
              AppL10n.apply(locale);
              addTearDown(() => AppL10n.apply(saved));
              final controller = _DesktopController();
              addTearDown(controller.dispose);
              await tester.pumpWidget(
                ChangeNotifierProvider<RecorderController>.value(
                  value: controller,
                  child: MaterialApp(
                    theme: brightness == Brightness.light
                        ? AppTheme.light
                        : AppTheme.dark,
                    locale: locale,
                    supportedLocales: AppL10n.supportedLocales,
                    localizationsDelegates: AppL10n.delegates,
                    builder: (context, child) => MediaQuery(
                      data: MediaQuery.of(context).copyWith(
                        textScaler: TextScaler.linear(scale),
                        disableAnimations: true,
                      ),
                      child: child!,
                    ),
                    home: const AppShell(),
                  ),
                ),
              );
              await tester.pumpAndSettle();
              await _checkWorkbench(tester, size);
              await _checkSettings(tester);
            },
            variant: TargetPlatformVariant.only(TargetPlatform.macOS),
          );
        }
      }
    }
  }
}

Finder _key(String value) => find.byKey(ValueKey(value));

Future<void> _checkWorkbench(WidgetTester tester, Size size) async {
  expect(_key('workbench-header'), findsOneWidget);
  expect(find.byType(TabBar), findsOneWidget);
  final row = _key('recording-row-$_path');
  expect(row.hitTestable(), findsOneWidget);
  expect(tester.takeException(), isNull);

  final pushed = size.width < AppBreakpoints.medium;
  if (pushed) {
    await tester.tap(row);
    await tester.pumpAndSettle();
  } else {
    expect(_key('workbench-detail-pane'), findsOneWidget);
  }
  expect(find.byType(RecordingDetailScreen), findsOneWidget);
  expect(_key('transcript-segment-timestamp-0'), findsOneWidget);
  expect(find.byType(InlinePlayer), findsOneWidget);
  expect(tester.takeException(), isNull);
  if (pushed) {
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
  }
}

Future<void> _checkSettings(WidgetTester tester) async {
  await tester.tap(_key('nav-settings'));
  await tester.pumpAndSettle();
  expect(_key('settings-general-group'), findsOneWidget);
  final categoryTop = tester.getTopLeft(_key('settings-content-general')).dy;
  expect(tester.takeException(), isNull);
  for (final category in [
    SettingsCategory.audioDevice,
    SettingsCategory.speech,
  ]) {
    final target = _key('settings-nav-${category.name}');
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
    final content = _key('settings-content-${category.name}');
    expect(content, findsOneWidget);
    expect(tester.getTopLeft(content).dy, categoryTop);
    if (category == SettingsCategory.audioDevice) {
      expect(_key('settings-audio-profile-group'), findsOneWidget);
      expect(_key('settings-wifi-join-mode'), findsOneWidget);
    } else {
      expect(_key('settings-asr-mode-choice'), findsOneWidget);
      expect(_key('settings-asr-local-download-source'), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  }
}
