// Settings Hub 「本地引擎」 group: model cards, download state badges,
// mirror URL / idle timeout / hotword context persistence, engine release,
// upgrade hint and delete flow.
//
// Every test runs offline: the fake model store never touches the network or
// the app container, the fake engine supervisor never spawns a helper, and the
// one real-store integration case talks only to a loopback port 0 server with
// `persistentConnection = false` whose short body fails the pinned
// content-length check.
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/asr_hub_test_helpers.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

void _ignoreLog(String message) {}

class _FakeTransferPlatform implements ModelTransferPlatform {
  @override
  Future<int> availableDiskBytes(String path) async => 8 * 1024 * 1024 * 1024;

  @override
  Future<Map<String, Object?>> systemProxySettings() async =>
      const <String, Object?>{};

  @override
  Future<int> beginActivity(String reason) async => 1;

  @override
  Future<void> endActivity(int id) async {}
}

class _LocalEngineController extends SettingsControlsController {
  _LocalEngineController(this.locale);

  final AppLocale locale;

  @override
  AppLocale get appLocale => locale;
}

class _FakeModelStore extends TranscriptionModelStore {
  _FakeModelStore() : super(platform: _FakeTransferPlatform());

  final Map<String, TranscriptionModelState> _states =
      <String, TranscriptionModelState>{};
  int refreshCount = 0;
  final List<String> downloadIds = <String>[];
  final List<String?> downloadMirrorUrls = <String?>[];
  final List<String> cancelledIds = <String>[];
  final List<String> deletedIds = <String>[];
  bool failDelete = false;

  bool get debugHasListeners => hasListeners;

  void setModelState(
    String modelId,
    TranscriptionModelStatus status, {
    int downloaded = 0,
    int? total,
    String? error,
  }) {
    final model = TranscriptionModelCatalog.byId(modelId);
    _states[modelId] = TranscriptionModelState(
      modelId: modelId,
      status: status,
      downloadedBytes: downloaded,
      totalBytes: total ?? model?.bytes ?? 0,
      error: error,
    );
    notifyListeners();
  }

  @override
  Future<void> refresh() async {
    refreshCount++;
  }

  @override
  TranscriptionModelState stateFor(String modelId) {
    final existing = _states[modelId];
    if (existing != null) return existing;
    final model = TranscriptionModelCatalog.byId(modelId);
    return TranscriptionModelState(
      modelId: modelId,
      status: TranscriptionModelStatus.notDownloaded,
      totalBytes: model?.bytes ?? 0,
    );
  }

  @override
  TranscriptionModelState stateOf(TranscriptionModel model) =>
      stateFor(model.id);

  @override
  bool isReady(String modelId) => stateFor(modelId).isReady;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async => null;

  @override
  Future<void> download(TranscriptionModel model, {String? mirrorUrl}) async {
    downloadIds.add(model.id);
    downloadMirrorUrls.add(mirrorUrl);
  }

  @override
  Future<void> cancel(String modelId) async {
    cancelledIds.add(modelId);
  }

  @override
  Future<void> deleteModel(String modelId) async {
    deletedIds.add(modelId);
    if (failDelete) {
      setModelState(
        modelId,
        TranscriptionModelStatus.failed,
        error: TranscriptionModelErrors.deleteFailed,
      );
      return;
    }
    setModelState(modelId, TranscriptionModelStatus.notDownloaded);
  }
}

class _TrackedHealthNotifier extends ValueNotifier<TranscriptionEngineHealth> {
  _TrackedHealthNotifier(super.value);

  bool get debugHasListeners => hasListeners;
}

class _FakeEngineService extends TranscriptionEngineService {
  _FakeEngineService()
    : _health = _TrackedHealthNotifier(
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.stopped,
        ),
      ),
      super.forTesting(logSink: _ignoreLog);

  final _TrackedHealthNotifier _health;
  int releaseCalls = 0;

  @override
  ValueListenable<TranscriptionEngineHealth> get health => _health;

  bool get debugHasListeners => _health.debugHasListeners;

  void emit(TranscriptionEngineState state) {
    _health.value = TranscriptionEngineHealth(
      state: state,
      port: state == TranscriptionEngineState.ready ? 43210 : null,
    );
  }

  @override
  Future<void> releaseNow() async {
    releaseCalls++;
    _health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.stopped,
    );
  }
}

Future<void> _pumpLocalEngine(
  WidgetTester tester, {
  required AppLocale locale,
  required SettingsControlsController controller,
  required TranscriptionModelStore store,
  required TranscriptionEngineService engine,
  Size size = const Size(720, 5600),
  double textScale = 1,
}) async {
  installSettingsSurfaceIsolation();
  addTearDown(clearSettingsSurfaceIsolation);
  addTearDown(controller.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(
      key: UniqueKey(),
      transcriptionModelStore: store,
      transcriptionEngineService: engine,
    ),
    locale: locale,
    size: size,
    textScale: textScale,
    controller: controller,
  );
  if (find.byKey(const ValueKey('settings-asr-hub')).evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('settings-asr-hub')),
      400,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 120,
    );
    await tester.pump();
  }
  await settleAsrHub(tester);
  await tester.pump();
}

SettingsControlsController _controllerWith({
  required AppLocale locale,
  Map<String, Object?>? localOptions,
  String? activeProfileId,
  String localLanguage = '',
  List<AsrProfile> extraProfiles = const <AsrProfile>[],
}) {
  final controller = _LocalEngineController(locale);
  final profiles = <AsrProfile>[...extraProfiles];
  if (localOptions != null) {
    profiles.add(
      AsrProfile(
        id: AsrLocalEngineOptions.profileId,
        label: 'Built-in local engine',
        provider: AsrProviderIds.inference,
        language: localLanguage,
        mode: AsrMode.batch,
        options: localOptions,
      ),
    );
  }
  controller.profilesDocument = AsrProfilesDocument(
    activeProfileId: activeProfileId,
    profiles: profiles,
  );
  for (final profile in profiles) {
    controller.profileCredentials[profile.id] =
        AsrProfileCredentialStatus.complete;
  }
  return controller;
}

Finder _textField(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

Future<void> _enter(WidgetTester tester, Key key, String text) async {
  final field = _textField(key);
  await tester.ensureVisible(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

String _expectedSize(int bytes) {
  const int mib = 1024 * 1024;
  const int gib = 1024 * mib;
  if (bytes >= gib) return '${(bytes / gib).toStringAsFixed(2)} GiB';
  return '${(bytes / mib).round()} MiB';
}

String? _expectedTierLabel(String tier, AppLocalizations l) {
  return switch (tier.trim().toLowerCase()) {
    'lightweight' => l.settingsAsrLocalTierLightweight,
    'default' => l.settingsAsrLocalTierDefault,
    'flagship' => l.settingsAsrLocalTierFlagship,
    'dialect' || 'cantonese' => l.settingsAsrLocalTierDialect,
    'multilingual' => l.settingsAsrLocalTierMultilingual,
    _ => null,
  };
}

String _expectedChecksumTooltip(TranscriptionModel model) =>
    model.files.map((file) => '${file.path}  ${file.sha256}').join('\n');

String _expectedSourceTooltip(TranscriptionModel model) {
  final revision = model.revision.length > 12
      ? model.revision.substring(0, 12)
      : model.revision;
  return '${model.repo}@$revision';
}

void main() {
  for (final entry in <(AppLocale, Locale)>[
    (AppLocale.zh, const Locale('zh')),
    (AppLocale.en, const Locale('en')),
  ]) {
    final locale = entry.$1;
    final flutterLocale = entry.$2;
    final localeName = locale == AppLocale.zh ? 'zh' : 'en';

    testWidgets(
      '$localeName: local engine group renders all catalog cards and copy',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _LocalEngineController(locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );

        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('settings-asr-group-local')),
              )
              .data,
          l.settingsAsrGroupLocal,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-group')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-reserved')),
          findsNothing,
        );
        expect(find.text(l.settingsAsrLocalPrivacyNote), findsOneWidget);
        expect(find.text(other.settingsAsrLocalPrivacyNote), findsNothing);
        expect(find.text(l.settingsAsrLocalEmptyHint), findsOneWidget);
        expect(find.text(other.settingsAsrLocalEmptyHint), findsNothing);
        expect(find.text(l.settingsAsrNoProfiles), findsOneWidget);
        expect(find.text(other.settingsAsrNoProfiles), findsNothing);

        for (final model in TranscriptionModelCatalog.models) {
          final card = find.byKey(
            ValueKey('settings-asr-local-model-${model.id}'),
          );
          expect(card, findsOneWidget, reason: model.id);
          expect(
            find.descendant(
              of: card,
              matching: find.text(model.displayName),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(
                l.settingsAsrLocalQuantSizeLine(
                  model.quant,
                  _expectedSize(model.bytes),
                ),
              ),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalLicenseLine(model.license)),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(
                l.settingsAsrLocalMemoryLine(model.minRamMb),
              ),
            ),
            findsOneWidget,
            reason: model.id,
          );
          final primaryFile = model.files.first;
          expect(
            find.descendant(
              of: card,
              matching: find.text(
                l.settingsAsrLocalChecksumLine(
                  primaryFile.sha256.substring(0, 12),
                ),
              ),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalSourceLine(model.repo)),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.byTooltip(_expectedChecksumTooltip(model)),
            findsOneWidget,
            reason: '${model.id}: full per-file checksum tooltip',
          );
          expect(
            find.byTooltip(_expectedSourceTooltip(model)),
            findsOneWidget,
            reason: '${model.id}: repo@revision tooltip',
          );
          expect(
            find.descendant(of: card, matching: find.text(primaryFile.path)),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(
                l.settingsAsrLocalFilesLine(model.files.length),
              ),
            ),
            findsOneWidget,
            reason: model.id,
          );
          final tierLabel = _expectedTierLabel(model.tier, l);
          if (tierLabel != null) {
            expect(
              find.descendant(of: card, matching: find.text(tierLabel)),
              findsOneWidget,
              reason: '${model.id}: tier badge',
            );
          }
          expect(
            find.byKey(ValueKey('settings-asr-local-tier-${model.id}')),
            tierLabel == null ? findsNothing : findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrStatusNotDownloaded),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalRecommendedBadge),
            ),
            model.recommended ? findsOneWidget : findsNothing,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalCurrentBadge),
            ),
            findsNothing,
            reason:
                '${model.id}: no profile is active, so no model is current',
          );
          expect(
            find.byKey(ValueKey('settings-asr-local-download-${model.id}')),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.byKey(ValueKey('settings-asr-local-select-${model.id}')),
            findsOneWidget,
            reason: model.id,
          );
        }

        expect(
          find.byTooltip(
            _expectedChecksumTooltip(TranscriptionModelCatalog.models.first),
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            l.settingsAsrLocalEngineStatus(
              l.settingsAsrLocalEngineStateStopped,
            ),
          ),
          findsOneWidget,
        );
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('settings-asr-local-release')),
              )
              .onPressed,
          isNull,
        );
        expect(store.refreshCount, 1);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: model states update badges, progress, actions and errors',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final controller = _LocalEngineController(locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        expect(store.debugHasListeners, isTrue);
        final model = TranscriptionModelCatalog.models.first;
        final id = model.id;

        final quarterBytes = (model.bytes * 25 + 99) ~/ 100;
        store.setModelState(
          id,
          TranscriptionModelStatus.downloading,
          downloaded: quarterBytes,
          total: model.bytes,
        );
        await tester.pump();
        expect(
          find.text(l.settingsAsrLocalStatusDownloading(25)),
          findsOneWidget,
        );
        final progress = find.byKey(
          ValueKey('settings-asr-local-progress-$id'),
        );
        expect(progress, findsOneWidget);
        expect(
          tester.widget<LinearProgressIndicator>(progress).value,
          closeTo(0.25, 0.001),
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-download-$id')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-resume-$id')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-delete-$id')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-cancel-$id')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('settings-asr-local-empty')), findsNothing);
        final semantics = tester.ensureSemantics();
        expect(
          find.bySemanticsLabel(l.settingsAsrLocalStatusDownloading(25)),
          findsWidgets,
        );
        semantics.dispose();

        final halfBytes = (model.bytes * 50 + 99) ~/ 100;
        store.setModelState(
          id,
          TranscriptionModelStatus.downloading,
          downloaded: halfBytes,
          total: model.bytes,
        );
        await tester.pump();
        expect(
          find.text(l.settingsAsrLocalStatusDownloading(50)),
          findsOneWidget,
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.verifying,
          downloaded: model.bytes,
          total: model.bytes,
        );
        await tester.pump();
        expect(find.text(l.settingsAsrLocalStatusVerifying), findsOneWidget);
        expect(
          find.byKey(ValueKey('settings-asr-local-progress-$id')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-cancel-$id')),
          findsOneWidget,
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.ready,
          downloaded: model.bytes,
          total: model.bytes,
        );
        await tester.pump();
        expect(find.text(l.settingsAsrLocalStatusReady), findsOneWidget);
        expect(find.byKey(const ValueKey('settings-asr-local-empty')), findsNothing);
        expect(
          find.byKey(ValueKey('settings-asr-local-download-$id')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-delete-$id')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-cancel-$id')),
          findsNothing,
        );

        final errorCases = <(String, String)>[
          (
            TranscriptionModelErrors.invalidModel,
            l.settingsAsrLocalErrorInvalidModel,
          ),
          (
            TranscriptionModelErrors.invalidSource,
            l.settingsAsrLocalErrorInvalidSource,
          ),
          (
            TranscriptionModelErrors.invalidMirrorUrl,
            l.settingsAsrLocalErrorInvalidMirrorUrl,
          ),
          (TranscriptionModelErrors.noSource, l.settingsAsrLocalErrorNoSource),
          (
            TranscriptionModelErrors.diskCheckFailed,
            l.settingsAsrLocalErrorDiskCheckFailed,
          ),
          (
            TranscriptionModelErrors.insufficientDiskSpace,
            l.settingsAsrLocalErrorInsufficientDiskSpace,
          ),
          (
            TranscriptionModelErrors.networkFailed,
            l.settingsAsrLocalErrorNetwork,
          ),
          (TranscriptionModelErrors.ioFailed, l.settingsAsrLocalErrorIo),
          (
            '${TranscriptionModelErrors.httpStatusPrefix}404',
            l.settingsAsrLocalErrorHttpStatus(404),
          ),
          (
            TranscriptionModelErrors.contentLengthMismatch,
            l.settingsAsrLocalErrorContentLength,
          ),
          (
            TranscriptionModelErrors.sizeMismatch,
            l.settingsAsrLocalErrorSizeMismatch,
          ),
          (
            TranscriptionModelErrors.checksumMismatch,
            l.settingsAsrLocalErrorChecksum,
          ),
          (
            TranscriptionModelErrors.invalidModelDir,
            l.settingsAsrLocalErrorInvalidFile,
          ),
          (
            TranscriptionModelErrors.missingFile,
            l.settingsAsrLocalErrorInvalidFile,
          ),
          (
            TranscriptionModelErrors.manifestWriteFailed,
            l.settingsAsrLocalErrorManifest,
          ),
          (
            TranscriptionModelErrors.proxyUnsupported,
            l.settingsAsrLocalErrorProxy,
          ),
          (
            TranscriptionModelErrors.deleteFailed,
            l.settingsAsrLocalErrorDelete,
          ),
          ('unexpected-code', l.settingsAsrLocalErrorGeneric),
        ];
        for (final (code, expected) in errorCases) {
          store.setModelState(id, TranscriptionModelStatus.failed, error: code);
          await tester.pump();
          expect(find.text(l.settingsAsrLocalStatusFailed), findsOneWidget);
          final errorText = find.byKey(
            ValueKey('settings-asr-local-error-$id'),
          );
          expect(errorText, findsOneWidget, reason: code);
          expect(
            tester.widget<Text>(errorText).data,
            expected,
            reason: code,
          );
          expect(
            find.byKey(ValueKey('settings-asr-local-download-$id')),
            findsOneWidget,
            reason: code,
          );
          expect(
            find.byKey(ValueKey('settings-asr-local-delete-$id')),
            findsOneWidget,
            reason: code,
          );
        }

        store.setModelState(id, TranscriptionModelStatus.failed);
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                find.byKey(ValueKey('settings-asr-local-error-$id')),
              )
              .data,
          l.settingsAsrLocalErrorGeneric,
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.failed,
          downloaded: 2048,
          error: TranscriptionModelErrors.networkFailed,
        );
        await tester.pump();
        expect(
          find.byKey(ValueKey('settings-asr-local-resume-$id')),
          findsOneWidget,
          reason: 'a failed download with a .part prefix offers resume',
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-download-$id')),
          findsNothing,
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.notDownloaded,
          downloaded: 4096,
        );
        await tester.pump();
        expect(
          find.byKey(ValueKey('settings-asr-local-resume-$id')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-download-$id')),
          findsNothing,
        );
        expect(find.text(l.settingsAsrLocalActionResume), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: selecting a model saves and activates the built-in profile',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final cloud = AsrProfile(
          id: 'p_groq001',
          label: 'Groq',
          provider: AsrProviderIds.openAi,
          baseUrl: 'https://api.groq.com/openai',
          model: 'whisper-large-v3-turbo',
          mode: AsrMode.batch,
          options: const <String, Object?>{'fieldProfile': 'openai'},
          secretRef: 'memory:p_groq001',
        );
        final controller = _controllerWith(
          locale: locale,
          activeProfileId: 'p_groq001',
          extraProfiles: <AsrProfile>[cloud],
        );
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );

        final target = TranscriptionModelCatalog.byId(
          'qwen3-asr-1.7b-8bit',
        )!;
        final select = find.byKey(
          ValueKey('settings-asr-local-select-${target.id}'),
        );
        expect(tester.widget<TextButton>(select).onPressed, isNotNull);
        await _tap(tester, select);

        expect(controller.savedProfiles, hasLength(1));
        final saved = controller.savedProfiles.single;
        expect(saved.id, AsrLocalEngineOptions.profileId);
        expect(saved.label, l.settingsAsrLocalProfileLabel);
        expect(saved.provider, AsrProviderIds.inference);
        expect(saved.baseUrl, isEmpty);
        expect(saved.model, isEmpty);
        expect(saved.mode, AsrMode.batch);
        expect(saved.secretRef, isNull);
        expect(
          saved.options[AsrLocalEngineOptions.optionEngine],
          AsrLocalEngineOptions.enginePcm2text,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionModelId],
          target.id,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionIdleTimeoutSeconds],
          AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
        );
        expect(
          saved.options.containsKey(AsrLocalEngineOptions.optionMirrorUrl),
          isFalse,
        );
        expect(
          saved.options.containsKey(
            AsrLocalEngineOptions.optionLocalEngineToken,
          ),
          isFalse,
        );
        expect(controller.activeProfileSets, <String?>[
          AsrLocalEngineOptions.profileId,
        ]);
        expect(controller.activeAsrProfileId, AsrLocalEngineOptions.profileId);
        expect(
          find.text(l.settingsAsrLocalModelSelected(target.displayName)),
          findsOneWidget,
        );
        await tester.pump();

        expect(
          find.byKey(ValueKey('settings-asr-local-current-${target.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(
            ValueKey(
              'settings-asr-local-current-'
              '${TranscriptionModelCatalog.defaultModelId}',
            ),
          ),
          findsNothing,
        );
        expect(
          tester
              .widget<TextButton>(
                find.byKey(ValueKey('settings-asr-local-select-${target.id}')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<TextButton>(
                find.byKey(
                  ValueKey(
                    'settings-asr-local-select-'
                    '${TranscriptionModelCatalog.defaultModelId}',
                  ),
                ),
              )
              .onPressed,
          isNotNull,
        );
        expect(
          find.byKey(
            ValueKey('settings-asr-profile-${AsrLocalEngineOptions.profileId}'),
          ),
          findsNothing,
          reason: 'built-in profile is managed by the local engine group',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-profile-p_groq001')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: mirror URL and idle timeout validate and save to the profile',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final controller = _controllerWith(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final idleKey = const ValueKey('settings-asr-local-idle-seconds');
        final mirrorKey = const ValueKey('settings-asr-local-mirror-url');
        expect(
          tester.widget<TextField>(_textField(idleKey)).controller!.text,
          '120',
        );
        expect(
          tester.widget<TextField>(_textField(mirrorKey)).controller!.text,
          isEmpty,
        );
        expect(
          tester
              .widget<TextField>(_textField(idleKey))
              .decoration
              ?.hintText,
          l.asrSettingsDefaultHint(
            AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
          ),
        );

        await _enter(tester, idleKey, '29');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        final rangeError = l.settingsAsrLocalIdleRangeError(
          AsrLocalEngineOptions.minIdleTimeoutSeconds,
          AsrLocalEngineOptions.maxIdleTimeoutSeconds,
          AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
        );
        expect(controller.savedProfiles, isEmpty);
        expect(find.text(rangeError), findsWidgets);

        await _enter(tester, idleKey, '1801');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        expect(controller.savedProfiles, isEmpty);

        await _enter(tester, idleKey, '240');
        await _enter(tester, mirrorKey, 'ftp://mirror.example/file');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        expect(controller.savedProfiles, isEmpty);
        expect(
          find.text(l.settingsAsrLocalErrorInvalidMirrorUrl),
          findsWidgets,
        );

        await _enter(tester, mirrorKey, 'https://mirror.example/file');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        expect(controller.savedProfiles, hasLength(1));
        final saved = controller.savedProfiles.single;
        expect(saved.id, AsrLocalEngineOptions.profileId);
        expect(saved.provider, AsrProviderIds.inference);
        expect(
          saved.options[AsrLocalEngineOptions.optionEngine],
          AsrLocalEngineOptions.enginePcm2text,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionModelId],
          TranscriptionModelCatalog.defaultModelId,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionIdleTimeoutSeconds],
          240,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionMirrorUrl],
          'https://mirror.example/file',
        );
        expect(
          controller.activeProfileSets,
          isEmpty,
          reason: 'saving engine settings must not switch the active profile',
        );
        expect(find.text(l.settingsAsrLocalSettingsSaved), findsOneWidget);
        await tester.pump();
        for (final model in TranscriptionModelCatalog.models) {
          expect(
            find.byKey(ValueKey('settings-asr-local-mirror-${model.id}')),
            findsOneWidget,
            reason: model.id,
          );
        }

        await _enter(tester, mirrorKey, '');
        await _enter(tester, idleKey, '1800');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        expect(controller.savedProfiles, hasLength(2));
        final second = controller.savedProfiles.last;
        expect(
          second.options[AsrLocalEngineOptions.optionIdleTimeoutSeconds],
          1800,
        );
        expect(
          second.options.containsKey(AsrLocalEngineOptions.optionMirrorUrl),
          isFalse,
        );
        await tester.pump();
        expect(
          find.byKey(
            ValueKey(
              'settings-asr-local-mirror-'
              '${TranscriptionModelCatalog.defaultModelId}',
            ),
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: download, cancel, resume and delete confirmation flow',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final controller = _controllerWith(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final model = TranscriptionModelCatalog.models.first;
        final id = model.id;
        const mirror = 'http://127.0.0.1:45678/file';
        await _enter(
          tester,
          const ValueKey('settings-asr-local-mirror-url'),
          'https://user:secret@mirror.example/file',
        );
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-download-$id')),
        );
        expect(
          store.downloadIds,
          isEmpty,
          reason: 'mirror URLs with userinfo must be rejected before download',
        );
        expect(
          find.text(l.settingsAsrLocalErrorInvalidMirrorUrl),
          findsWidgets,
        );
        await _enter(
          tester,
          const ValueKey('settings-asr-local-mirror-url'),
          mirror,
        );
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-download-$id')),
        );
        expect(store.downloadIds, <String>[id]);
        expect(store.downloadMirrorUrls, <String?>[mirror]);

        store.setModelState(
          id,
          TranscriptionModelStatus.downloading,
          downloaded: model.bytes ~/ 10,
        );
        await tester.pump();
        expect(
          find.byKey(ValueKey('settings-asr-local-cancel-$id')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-delete-$id')),
          findsNothing,
        );
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-cancel-$id')),
        );
        expect(store.cancelledIds, <String>[id]);

        store.setModelState(
          id,
          TranscriptionModelStatus.notDownloaded,
          downloaded: 4096,
        );
        await tester.pump();
        final resume = find.byKey(
          ValueKey('settings-asr-local-resume-$id'),
        );
        expect(resume, findsOneWidget);
        expect(
          find.descendant(
            of: resume,
            matching: find.text(l.settingsAsrLocalActionResume),
          ),
          findsOneWidget,
        );
        await _tap(tester, resume);
        expect(store.downloadIds, <String>[id, id]);
        expect(store.downloadMirrorUrls.last, mirror);

        store.setModelState(
          id,
          TranscriptionModelStatus.ready,
          downloaded: model.bytes,
        );
        await tester.pump();
        expect(find.text(l.settingsAsrLocalStatusReady), findsOneWidget);

        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-delete-$id')),
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-delete-dialog')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrLocalDeleteTitle), findsOneWidget);
        expect(
          find.text(
            l.settingsAsrLocalDeleteBody(
              model.displayName,
              _expectedSize(model.bytes),
            ),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-delete-in-use-warning')),
          findsNothing,
        );
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-local-delete-cancel')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(store.deletedIds, isEmpty);
        expect(
          find.byKey(ValueKey('settings-asr-local-model-$id')),
          findsOneWidget,
        );

        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-delete-$id')),
        );
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-local-delete-confirm')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(store.deletedIds, <String>[id]);
        expect(
          engine.releaseCalls,
          0,
          reason: 'deleting a non-current model must not release the helper',
        );
        expect(
          find.text(l.settingsAsrLocalDeleted(model.displayName)),
          findsOneWidget,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                find.byKey(ValueKey('settings-asr-local-status-$id')),
              )
              .data,
          l.settingsAsrStatusNotDownloaded,
        );

        final currentId = TranscriptionModelCatalog.defaultModelId;
        final current = TranscriptionModelCatalog.byId(currentId)!;
        store.setModelState(
          currentId,
          TranscriptionModelStatus.ready,
          downloaded: current.bytes,
        );
        await tester.pump();
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-delete-$currentId')),
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-delete-in-use-warning')),
          findsOneWidget,
        );
        expect(
          find.text(l.settingsAsrLocalDeleteInUseWarning(current.displayName)),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-local-delete-cancel')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        store.failDelete = true;
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-delete-$currentId')),
        );
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-local-delete-confirm')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(store.deletedIds, contains(currentId));
        expect(
          engine.releaseCalls,
          1,
          reason: 'deleting the in-use model actively releases the helper',
        );
        expect(find.text(l.settingsAsrLocalErrorDelete), findsWidgets);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('$localeName: engine health states and release action', (
      tester,
    ) async {
      final l = lookupAppLocalizations(flutterLocale);
      final controller = _LocalEngineController(locale);
      final store = _FakeModelStore();
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: locale,
        controller: controller,
        store: store,
        engine: engine,
      );
      expect(engine.debugHasListeners, isTrue);
      final release = find.byKey(const ValueKey('settings-asr-local-release'));
      final status = find.byKey(
        const ValueKey('settings-asr-local-engine-status'),
      );

      engine.emit(TranscriptionEngineState.starting);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateStarting),
      );
      expect(tester.widget<OutlinedButton>(release).onPressed, isNotNull);

      engine.emit(TranscriptionEngineState.ready);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateReady),
      );
      await _tap(tester, release);
      expect(engine.releaseCalls, 1);
      expect(find.text(l.settingsAsrLocalReleaseDone), findsOneWidget);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateStopped),
      );
      expect(tester.widget<OutlinedButton>(release).onPressed, isNull);

      engine.emit(TranscriptionEngineState.failed);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateFailed),
      );
      expect(tester.widget<OutlinedButton>(release).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      '$localeName: hotword context input follows supportsContext and saves',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _controllerWith(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        const contextKey = ValueKey('settings-asr-local-context');
        const contextHelpKey = ValueKey('settings-asr-local-context-help');
        // The default model is Qwen3-ASR-0.6B, which supports context.
        expect(find.byKey(contextKey), findsOneWidget);
        expect(find.byKey(contextHelpKey), findsOneWidget);
        expect(find.text(l.settingsAsrLocalContextLabel), findsOneWidget);
        expect(find.text(l.settingsAsrLocalContextHelp), findsOneWidget);
        expect(find.text(other.settingsAsrLocalContextLabel), findsNothing);
        expect(find.text(other.settingsAsrLocalContextHelp), findsNothing);
        expect(
          tester
              .widget<TextField>(_textField(contextKey))
              .decoration
              ?.hintText,
          l.settingsAsrLocalContextHint,
        );

        await _enter(tester, contextKey, '  Apple, Vision Pro  ');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        expect(controller.savedProfiles, hasLength(1));
        var saved = controller.savedProfiles.last;
        expect(
          saved.options[AsrLocalEngineOptions.optionModelId],
          TranscriptionModelCatalog.defaultModelId,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionContext],
          'Apple, Vision Pro',
        );
        expect(find.text(l.settingsAsrLocalSettingsSaved), findsOneWidget);
        await tester.pump();
        expect(
          tester.widget<TextField>(_textField(contextKey)).controller!.text,
          'Apple, Vision Pro',
        );

        // Selecting a model without context support hides the input.
        final glm = TranscriptionModelCatalog.byId('glm-asr-nano-2512-4bit')!;
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-select-${glm.id}')),
        );
        expect(find.byKey(contextKey), findsNothing);
        expect(find.byKey(contextHelpKey), findsNothing);
        expect(find.text(l.settingsAsrLocalContextLabel), findsNothing);
        expect(
          find.byKey(ValueKey('settings-asr-local-current-${glm.id}')),
          findsOneWidget,
        );
        saved = controller.savedProfiles.last;
        expect(saved.options[AsrLocalEngineOptions.optionModelId], glm.id);
        expect(
          find.text(l.settingsAsrLocalModelSelected(glm.displayName)),
          findsOneWidget,
        );
        await tester.pump();

        // Selecting a context-capable Qwen3 model shows it again; clearing the
        // field removes the saved option.
        final flagship = TranscriptionModelCatalog.byId(
          'qwen3-asr-1.7b-8bit',
        )!;
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-select-${flagship.id}')),
        );
        expect(find.byKey(contextKey), findsOneWidget);
        expect(find.byKey(contextHelpKey), findsOneWidget);
        await _enter(tester, contextKey, '   ');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        saved = controller.savedProfiles.last;
        expect(
          saved.options[AsrLocalEngineOptions.optionModelId],
          flagship.id,
        );
        expect(
          saved.options.containsKey(AsrLocalEngineOptions.optionContext),
          isFalse,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: legacy local model shows re-download hint until a new model is selected',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _controllerWith(
          locale: locale,
          activeProfileId: AsrLocalEngineOptions.profileId,
          localOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionEngine:
                AsrLocalEngineOptions.enginePcm2text,
            AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-q4km',
          },
        );
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final hint = find.byKey(
          const ValueKey('settings-asr-local-model-upgraded'),
        );
        expect(hint, findsOneWidget);
        expect(tester.widget<Text>(hint).data, l.settingsAsrLocalModelUpgraded);
        expect(find.text(l.settingsAsrLocalModelUpgraded), findsOneWidget);
        expect(find.text(other.settingsAsrLocalModelUpgraded), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-empty')),
          findsOneWidget,
        );
        for (final model in TranscriptionModelCatalog.models) {
          expect(
            find.byKey(ValueKey('settings-asr-local-current-${model.id}')),
            findsNothing,
            reason: '${model.id}: legacy id must not mark a model current',
          );
        }

        final target = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        await _tap(
          tester,
          find.byKey(ValueKey('settings-asr-local-select-${target.id}')),
        );
        expect(controller.savedProfiles, hasLength(1));
        final saved = controller.savedProfiles.single;
        expect(
          saved.options[AsrLocalEngineOptions.optionModelId],
          target.id,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-current-${target.id}')),
          findsOneWidget,
        );
        expect(hint, findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-context')),
          findsOneWidget,
        );
        expect(
          find.text(l.settingsAsrLocalModelSelected(target.displayName)),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  test('catalog lists the five MLX directory models with Qwen3-ASR default', () {
    expect(TranscriptionModelCatalog.catalogVersion, '2');
    expect(TranscriptionModelCatalog.defaultModelId, 'qwen3-asr-0.6b-8bit');
    expect(
      TranscriptionModelCatalog.models.map((model) => model.id).toList(),
      const <String>[
        'cohere-transcribe-2.0-nano-8bit',
        'qwen3-asr-0.6b-8bit',
        'qwen3-asr-1.7b-8bit',
        'glm-asr-nano-2512-4bit',
        'whisper-large-v3-turbo-asr-8bit',
      ],
    );
    final defaultModel = TranscriptionModelCatalog.byId(
      TranscriptionModelCatalog.defaultModelId,
    )!;
    expect(defaultModel.recommended, isTrue);
    expect(defaultModel.displayName, 'Qwen3-ASR-0.6B');
    expect(
      TranscriptionModelCatalog.models
          .where((model) => model.recommended)
          .map((model) => model.id)
          .toList(),
      <String>[TranscriptionModelCatalog.defaultModelId],
    );

    final sha256 = RegExp(r'^[0-9a-f]{64}$');
    final revision = RegExp(r'^[0-9a-f]{40}$');
    for (final model in TranscriptionModelCatalog.models) {
      expect(model.displayName.trim(), isNotEmpty, reason: model.id);
      expect(model.family.trim(), isNotEmpty, reason: model.id);
      expect(model.quant.trim(), isNotEmpty, reason: model.id);
      expect(model.license.trim(), isNotEmpty, reason: model.id);
      expect(model.languages, isNotEmpty, reason: model.id);
      expect(model.minRamMb, greaterThan(0), reason: model.id);
      expect(model.tier.trim(), isNotEmpty, reason: model.id);
      expect(model.repo, startsWith('mlx-community/'), reason: model.id);
      expect(revision.hasMatch(model.revision), isTrue, reason: model.id);
      expect(model.files, isNotEmpty, reason: model.id);
      expect(model.fileCount, model.files.length, reason: model.id);
      expect(
        model.files.map((file) => file.path).toSet().length,
        model.files.length,
        reason: '${model.id}: unique relative paths',
      );
      var total = 0;
      for (final file in model.files) {
        expect(file.path.trim(), isNotEmpty, reason: model.id);
        expect(file.path.contains('..'), isFalse, reason: model.id);
        expect(file.bytes, greaterThan(0), reason: '${model.id}/${file.path}');
        expect(
          sha256.hasMatch(file.sha256),
          isTrue,
          reason: '${model.id}/${file.path}',
        );
        expect(file.required, isTrue, reason: '${model.id}/${file.path}');
        total += file.bytes;
      }
      expect(model.bytes, total, reason: model.id);
      final source = model.sources.single;
      expect(source.kind, TranscriptionModelSourceKind.huggingFace);
      expect(source.repo, model.repo);
      expect(source.revision, model.revision);
      expect(model.sourceUrls.length, model.files.length);
      expect(
        model.sourceUrls,
        <String>[
          for (final file in model.files)
            'https://huggingface.co/${model.repo}/resolve/${model.revision}/${file.path}',
        ],
        reason: model.id,
      );
      expect(TranscriptionModelCatalog.byId(model.id), same(model));
    }
  });

  test('catalog language capabilities match each model family', () {
    final cohere = TranscriptionModelCatalog.byId(
      'cohere-transcribe-2.0-nano-8bit',
    )!;
    expect(cohere.family, 'cohere_asr_v2');
    expect(cohere.quant, '8bit');
    expect(cohere.license, 'Apache-2.0');
    expect(cohere.tier, 'lightweight');
    expect(cohere.minRamMb, 1024);
    expect(cohere.languages, const <String>[
      'ar',
      'de',
      'el',
      'en',
      'es',
      'fr',
      'it',
      'ja',
      'ko',
      'nl',
      'pl',
      'pt',
      'vi',
      'zh',
    ]);
    expect(cohere.isoLanguageCodes, isTrue);
    expect(cohere.needsPunctuationFix, isTrue);
    expect(cohere.supportsContext, isFalse);
    expect(cohere.files, hasLength(11));

    for (final (id, tier, minRamMb) in const <(String, String, int)>[
      ('qwen3-asr-0.6b-8bit', 'default', 2048),
      ('qwen3-asr-1.7b-8bit', 'flagship', 4096),
    ]) {
      final model = TranscriptionModelCatalog.byId(id)!;
      expect(model.family, 'qwen3_asr');
      expect(model.quant, '8bit');
      expect(model.license, 'Apache-2.0');
      expect(model.tier, tier);
      expect(model.minRamMb, minRamMb);
      expect(model.languages, const <String>[
        '30 languages',
        '22 Chinese dialects',
      ]);
      expect(model.isoLanguageCodes, isFalse);
      expect(model.needsPunctuationFix, isFalse);
      expect(model.supportsContext, isTrue);
      expect(model.files, hasLength(9));
    }

    final glm = TranscriptionModelCatalog.byId('glm-asr-nano-2512-4bit')!;
    expect(glm.family, 'glmasr');
    expect(glm.quant, '4bit');
    expect(glm.license, 'MIT');
    expect(glm.tier, 'dialect');
    expect(glm.minRamMb, 2048);
    expect(glm.languages, const <String>['zh', 'en', 'yue']);
    expect(glm.isoLanguageCodes, isFalse);
    expect(glm.needsPunctuationFix, isFalse);
    expect(glm.supportsContext, isFalse);
    expect(glm.files, hasLength(5));

    final whisper = TranscriptionModelCatalog.byId(
      'whisper-large-v3-turbo-asr-8bit',
    )!;
    expect(whisper.family, 'whisper');
    expect(whisper.quant, '8bit');
    expect(whisper.license, 'MIT');
    expect(whisper.tier, 'multilingual');
    expect(whisper.minRamMb, 2048);
    expect(whisper.languages, const <String>['99 languages']);
    expect(whisper.isoLanguageCodes, isFalse);
    expect(whisper.needsPunctuationFix, isTrue);
    expect(whisper.supportsContext, isFalse);
    expect(whisper.files, hasLength(12));

    expect(
      TranscriptionModelCatalog.models
          .where((model) => model.supportsContext)
          .map((model) => model.id)
          .toList(),
      const <String>['qwen3-asr-0.6b-8bit', 'qwen3-asr-1.7b-8bit'],
    );
  });

  test(
    'AsrLocalEngineProfile gates context on supportsContext and tracks language',
    () {
      AsrProfile local({
        required String modelId,
        String language = '',
        Map<String, Object?> options = const <String, Object?>{},
      }) => AsrProfile(
        id: AsrLocalEngineOptions.profileId,
        label: 'Local',
        provider: AsrProviderIds.inference,
        language: language,
        mode: AsrMode.batch,
        options: <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
          AsrLocalEngineOptions.optionModelId: modelId,
          ...options,
        },
      );

      final qwen = local(
        modelId: 'qwen3-asr-0.6b-8bit',
        language: 'zh',
        options: const <String, Object?>{
          AsrLocalEngineOptions.optionContext: '  Apple, Vision Pro  ',
        },
      );
      expect(AsrLocalEngineProfile.supportsContext(qwen), isTrue);
      expect(AsrLocalEngineProfile.contextOf(qwen), 'Apple, Vision Pro');

      final glm = local(
        modelId: 'glm-asr-nano-2512-4bit',
        options: const <String, Object?>{
          AsrLocalEngineOptions.optionContext: 'ignored terms',
        },
      );
      expect(AsrLocalEngineProfile.supportsContext(glm), isFalse);
      expect(AsrLocalEngineProfile.contextOf(glm), isEmpty);

      final unknown = local(modelId: 'not-a-catalog-model');
      expect(AsrLocalEngineProfile.supportsContext(unknown), isFalse);
      expect(AsrLocalEngineProfile.contextOf(unknown), isEmpty);

      final qwenNoContext = local(modelId: 'qwen3-asr-0.6b-8bit');
      expect(AsrLocalEngineProfile.contextOf(qwenNoContext), isEmpty);
      expect(AsrLocalEngineProfile.sameLaunchParams(qwen, qwen), isTrue);
      expect(
        AsrLocalEngineProfile.sameLaunchParams(
          qwenNoContext,
          qwenNoContext.copyWith(language: 'en'),
        ),
        isFalse,
        reason: 'changing language restarts the helper',
      );
      expect(
        AsrLocalEngineProfile.sameLaunchParams(
          qwen,
          qwen.copyWith(
            options: <String, Object?>{
              ...qwen.options,
              AsrLocalEngineOptions.optionContext: 'different',
            },
          ),
        ),
        isTrue,
        reason: 'context is request-scoped and does not restart the helper',
      );
      expect(
        AsrLocalEngineProfile.sameLaunchParams(
          glm,
          local(
            modelId: 'glm-asr-nano-2512-4bit',
            options: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: 'different',
            },
          ),
        ),
        isTrue,
        reason: 'models without context ignore the context option',
      );
    },
  );

  testWidgets(
    'local engine profile language selection survives option and model saves',
    (tester) async {
      final controller = _controllerWith(
        locale: AppLocale.zh,
        activeProfileId: AsrLocalEngineOptions.profileId,
        localLanguage: 'zh',
        localOptions: const <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
          AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
          AsrLocalEngineOptions.optionIdleTimeoutSeconds: 300,
        },
      );
      final store = _FakeModelStore();
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: AppLocale.zh,
        controller: controller,
        store: store,
        engine: engine,
      );
      await _enter(
        tester,
        const ValueKey('settings-asr-local-idle-seconds'),
        '240',
      );
      await _enter(
        tester,
        const ValueKey('settings-asr-local-context'),
        'Apple, Vision Pro',
      );
      await _tap(
        tester,
        find.byKey(const ValueKey('settings-asr-local-save-settings')),
      );
      expect(controller.savedProfiles, hasLength(1));
      expect(controller.savedProfiles.last.language, 'zh');

      await _tap(
        tester,
        find.byKey(
          const ValueKey('settings-asr-local-select-qwen3-asr-1.7b-8bit'),
        ),
      );
      expect(controller.savedProfiles, hasLength(2));
      final selected = controller.savedProfiles.last;
      expect(selected.language, 'zh');
      expect(
        selected.options[AsrLocalEngineOptions.optionModelId],
        'qwen3-asr-1.7b-8bit',
      );
      expect(
        selected.options[AsrLocalEngineOptions.optionContext],
        'Apple, Vision Pro',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'saved local model without an active local profile has no current badge',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const savedModelId = 'qwen3-asr-1.7b-8bit';
      final controller = _controllerWith(
        locale: AppLocale.zh,
        activeProfileId: null,
        localOptions: const <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
          AsrLocalEngineOptions.optionModelId: savedModelId,
        },
      );
      final store = _FakeModelStore();
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: AppLocale.zh,
        controller: controller,
        store: store,
        engine: engine,
      );

      for (final model in TranscriptionModelCatalog.models) {
        expect(
          find.byKey(ValueKey('settings-asr-local-current-${model.id}')),
          findsNothing,
          reason: '${model.id}: local engine is not the active profile',
        );
      }
      expect(
        find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
        findsNothing,
        reason: 'a current catalog model requires no upgrade hint',
      );
      final savedCurrent = find.byKey(
        const ValueKey('settings-asr-local-select-$savedModelId'),
      );
      expect(tester.widget<TextButton>(savedCurrent).onPressed, isNotNull);
      expect(
        find.descendant(
          of: savedCurrent,
          matching: find.text(l.settingsAsrLocalActionSetActive),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('existing local profile options prefill the engine group', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    const savedModelId = 'qwen3-asr-1.7b-8bit';
    final controller = _controllerWith(
      locale: AppLocale.zh,
      activeProfileId: AsrLocalEngineOptions.profileId,
      localOptions: const <String, Object?>{
        AsrLocalEngineOptions.optionEngine:
            AsrLocalEngineOptions.enginePcm2text,
        AsrLocalEngineOptions.optionModelId: savedModelId,
        AsrLocalEngineOptions.optionIdleTimeoutSeconds: 300,
        AsrLocalEngineOptions.optionMirrorUrl: 'https://mirror.example/file',
      },
    );
    final store = _FakeModelStore();
    final engine = _FakeEngineService();
    await _pumpLocalEngine(
      tester,
      locale: AppLocale.zh,
      controller: controller,
      store: store,
      engine: engine,
    );
    expect(
      tester
          .widget<TextField>(
            _textField(const ValueKey('settings-asr-local-idle-seconds')),
          )
          .controller!
          .text,
      '300',
    );
    expect(
      tester
          .widget<TextField>(
            _textField(const ValueKey('settings-asr-local-mirror-url')),
          )
          .controller!
          .text,
      'https://mirror.example/file',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-current-$savedModelId')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
      findsNothing,
    );
    expect(
      find.byKey(
        ValueKey(
          'settings-asr-local-current-${TranscriptionModelCatalog.defaultModelId}',
        ),
      ),
      findsNothing,
    );
    expect(
      find.text(
        l.settingsAsrLocalMirrorLine('https://mirror.example/file'),
      ),
      findsWidgets,
    );
    expect(
      tester
          .widget<TextButton>(
            find.byKey(
              const ValueKey('settings-asr-local-select-$savedModelId'),
            ),
          )
          .onPressed,
      isNull,
      reason: 'current model is already active',
    );
    expect(
      tester
          .widget<TextButton>(
            find.byKey(
              ValueKey(
                'settings-asr-local-select-'
                '${TranscriptionModelCatalog.defaultModelId}',
              ),
            ),
          )
          .onPressed,
      isNotNull,
    );
    expect(
      find.byKey(
        ValueKey('settings-asr-profile-${AsrLocalEngineOptions.profileId}'),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('unknown local model ids are not shown as the current model', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final controller = _controllerWith(
      locale: AppLocale.zh,
      activeProfileId: AsrLocalEngineOptions.profileId,
      localOptions: const <String, Object?>{
        AsrLocalEngineOptions.optionEngine:
            AsrLocalEngineOptions.enginePcm2text,
        AsrLocalEngineOptions.optionModelId: 'not-a-catalog-model',
      },
    );
    final store = _FakeModelStore();
    final engine = _FakeEngineService();
    await _pumpLocalEngine(
      tester,
      locale: AppLocale.zh,
      controller: controller,
      store: store,
      engine: engine,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
      findsOneWidget,
    );
    expect(find.text(l.settingsAsrLocalModelUpgraded), findsOneWidget);
    for (final model in TranscriptionModelCatalog.models) {
      expect(
        find.byKey(ValueKey('settings-asr-local-current-${model.id}')),
        findsNothing,
        reason: '${model.id} must not be marked current for an unknown id',
      );
      expect(
        tester
            .widget<TextButton>(
              find.byKey(ValueKey('settings-asr-local-select-${model.id}')),
            )
            .onPressed,
        isNotNull,
        reason: '${model.id} stays selectable so the user can recover',
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('leaving the page unsubscribes store and engine listeners', (
    tester,
  ) async {
    final controller = _LocalEngineController(AppLocale.zh);
    final store = _FakeModelStore();
    final engine = _FakeEngineService();
    await _pumpLocalEngine(
      tester,
      locale: AppLocale.zh,
      controller: controller,
      store: store,
      engine: engine,
    );
    expect(store.debugHasListeners, isTrue);
    expect(engine.debugHasListeners, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(store.debugHasListeners, isFalse);
    expect(engine.debugHasListeners, isFalse);
    store.setModelState(
      TranscriptionModelCatalog.models.first.id,
      TranscriptionModelStatus.ready,
    );
    engine.emit(TranscriptionEngineState.ready);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('local engine group has no overflow at narrow widths and 2x', (
    tester,
  ) async {
    for (final size in const <Size>[Size(520, 2200), Size(320, 2200)]) {
      final controller = _LocalEngineController(AppLocale.en);
      final store = _FakeModelStore();
      store.setModelState(
        'cohere-transcribe-2.0-nano-8bit',
        TranscriptionModelStatus.downloading,
        downloaded: 123456,
      );
      store.setModelState(
        'qwen3-asr-1.7b-8bit',
        TranscriptionModelStatus.failed,
        error: TranscriptionModelErrors.insufficientDiskSpace,
      );
      final engine = _FakeEngineService()
        ..emit(TranscriptionEngineState.ready);
      await _pumpLocalEngine(
        tester,
        locale: AppLocale.en,
        controller: controller,
        store: store,
        engine: engine,
        size: size,
        textScale: 2,
      );
      expect(tester.takeException(), isNull, reason: '$size');
      final listWidth = tester
          .getSize(find.byKey(const ValueKey('settings-asr-profile-list')))
          .width;
      expect(listWidth, greaterThan(0));
      for (final model in TranscriptionModelCatalog.models) {
        final card = find.byKey(
          ValueKey('settings-asr-local-model-${model.id}'),
        );
        expect(card, findsOneWidget, reason: '${model.id} @ $size');
        expect(
          tester.getSize(card).width,
          lessThanOrEqualTo(listWidth + 0.5),
          reason: '${model.id} @ $size',
        );
        expect(
          tester.getSize(card).height,
          greaterThan(0),
          reason: '${model.id} @ $size',
        );
      }
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings-asr-local-mirror-url')),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$size scrolled');
    }
  });

  testWidgets(
    'real store uses the custom local mirror and surfaces a mismatch offline',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('en'));
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);

      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('anker_local_engine_mirror_'),
      );
      expect(tempDir, isNotNull);
      final server = await tester.runAsync(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      );
      expect(server, isNotNull);
      final requests = <String>[];
      server!.listen((request) {
        requests.add(request.uri.path);
        request.response.persistentConnection = false;
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentLength = 4;
        request.response.add(const <int>[0x01, 0x02, 0x03, 0x04]);
        request.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
      });
      addTearDown(() async {
        try {
          if (await tempDir!.exists()) await tempDir.delete(recursive: true);
        } catch (_) {}
      });

      final store = TranscriptionModelStore(
        platform: _FakeTransferPlatform(),
        rootOverride: tempDir,
      );
      final controller = _LocalEngineController(AppLocale.en);
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: AppLocale.en,
        controller: controller,
        store: store,
        engine: engine,
      );
      final model = TranscriptionModelCatalog.models.first;
      final id = model.id;
      final mirrorUrl = 'http://127.0.0.1:${server.port}/mirror';
      final allowedPaths = <String>{
        for (final file in model.files.take(3)) '/mirror/${file.path}',
      };
      await _enter(
        tester,
        const ValueKey('settings-asr-local-mirror-url'),
        mirrorUrl,
      );
      await tester.tap(
        find.byKey(ValueKey('settings-asr-local-download-$id')),
      );
      await tester.pump();
      for (var i = 0; i < 300; i++) {
        if (store.stateFor(id).status == TranscriptionModelStatus.failed) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      await tester.pump();
      expect(requests, isNotEmpty);
      expect(requests.length, lessThanOrEqualTo(3));
      expect(requests.toSet().length, requests.length);
      expect(
        requests.every(allowedPaths.contains),
        isTrue,
        reason:
            'mirror root URL must be joined with each relative file path: '
            '$requests',
      );
      final state = store.stateFor(id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(find.text(l.settingsAsrLocalStatusFailed), findsOneWidget);
      expect(
        find.text(l.settingsAsrLocalErrorContentLength),
        findsOneWidget,
      );
      final dir = Directory('${tempDir!.path}${Platform.pathSeparator}$id');
      final entries = await tester.runAsync(
        () async => dir.existsSync() ? dir.listSync() : const <FileSystemEntity>[],
      );
      expect(entries, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
