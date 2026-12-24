// English layout matrix coverage across the supported window sizes and text
// scales.
//
// This file drives the same thirteen (size x scale) scenarios as the
// framework layout matrix, but pins the app to English and exercises the
// library (empty, live recording, selection), settings (ASR unconfigured and
// configured), recording detail, scan sheet and Wi-Fi join sheet.
//
// Truncation policy
// -----------------
// Key copy must lay out without exceeding its max lines. A small, explicit
// whitelist of single-line surfaces may ellipsize; every whitelisted surface
// whose full copy is carried by a tooltip is asserted through that tooltip:
//   * Workbench header title, device name, status line (tooltip only when the
//     line overflows) and the non-compact record button label.
//   * Workbench live take pill (single-line state word; no tooltip required).
//   * Local library row title (manual tooltip carries the full title).
//   * Selection count label (tooltip carries "Selected: N").
//   * Settings page title, ASR field labels and AdaptiveSegmented dropdown
//     trigger (tooltips carry the full copy).
//   * Scan device row name/subtitle (tooltips) and device status pills.
//   * Recording detail AppBar title (tooltip) and the single-line meta row.
//   * Embedded live hero title (tooltip) and take-state line.
//   * Navigation labels and secondary sheet action labels may wrap/ellipsize
//     inside their own controls; their surfaces are still checked for
//     overflow exceptions.
// Everything else asserted here is required to keep didExceedMaxLines false.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_text.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/adaptive_segmented.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

class _MatrixController extends SettingsControlsController {
  _MatrixController({bool asrConfigured = false})
    : _asrConfigured = asrConfigured {
    final local = AsrProfile(
      id: AsrLocalEngineOptions.profileId,
      label: 'Built-in local engine',
      provider: AsrProviderIds.inference,
      mode: AsrMode.batch,
      options: const <String, Object?>{
        AsrLocalEngineOptions.optionEngine:
            AsrLocalEngineOptions.enginePcm2text,
        AsrLocalEngineOptions.optionModelId:
            TranscriptionModelCatalog.defaultModelId,
      },
    );
    if (asrConfigured) {
      profilesDocument = AsrProfilesDocument(
        activeProfileId: cloudProfileId,
        profiles: <AsrProfile>[
          AsrProfile(
            id: cloudProfileId,
            label: 'OpenAI',
            provider: AsrProviderIds.openAi,
            baseUrl: 'https://api.example.com',
            model: 'gpt-transcribe',
            mode: AsrMode.auto,
            options: const <String, Object?>{'fieldProfile': 'openai'},
            secretRef: 'memory:$cloudProfileId',
            verifiedAt: '2026-12-20T10:00:00Z',
          ),
          local,
        ],
      );
      profileCredentials = <String, AsrProfileCredentialStatus>{
        cloudProfileId: AsrProfileCredentialStatus.complete,
        AsrLocalEngineOptions.profileId: AsrProfileCredentialStatus.complete,
      };
    } else {
      profilesDocument = AsrProfilesDocument(
        profiles: <AsrProfile>[local],
      );
      profileCredentials = <String, AsrProfileCredentialStatus>{
        AsrLocalEngineOptions.profileId: AsrProfileCredentialStatus.complete,
      };
    }
  }

  static const String cloudProfileId = 'p_matrix_cloud';
  static const String wifiSsid = 'D3200-WiFi';
  static const String wifiPassword = 'password123';
  static final WifiEndpoint wifiEndpoint = WifiEndpoint(
    ssid: wifiSsid,
    password: wifiPassword,
    ip: '192.168.4.1',
    port: 4433,
  );

  final bool _asrConfigured;

  final Map<String, RecordingViewData> _views = <String, RecordingViewData>{};
  final ValueNotifier<LocalTranscriptionProgress?> _transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);
  final List<AudioProfile> appliedProfiles = <AudioProfile>[];

  RecordingReference? _current;
  bool takeMayBeOpen = false;

  /// Keep the controller's saved language preference aligned with the pinned
  /// English locale used by [pumpLocalized]. The settings language row then
  /// shows the English option instead of "Follow system".
  @override
  AppLocale get appLocale => AppLocale.en;

  @override
  bool get asrConfigured => _asrConfigured;

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      _transcription;

  @override
  void setAudioProfile(AudioProfile profile) {
    appliedProfiles.add(profile);
    if (audioProfile == profile) return;
    audioProfile = profile;
    notifyListeners();
  }

  @override
  RecordingReference? get currentRecordingReference => _current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      _views[reference.key] ?? super.recordingView(reference);

  void seedView(RecordingViewData view) {
    _views[view.reference.key] = view;
  }

  @override
  bool get deviceTakeMayBeOpen => takeMayBeOpen;

  @override
  Duration? localDurationForPath(String path) => null;

  @override
  List<TranscriptSpeaker> transcriptSpeakersForPath(String path) =>
      const <TranscriptSpeaker>[];

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> connect(ScannedDevice device) async {}

  @override
  void resetScanBackoff() {}

  @override
  Future<bool> startRecord() async => false;

  @override
  Future<void> pauseRecord() async {}

  @override
  Future<void> resumeRecord() async {}

  @override
  Future<void> stopRecord() async {}

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: '',
      ssid: wifiSsid,
      password: wifiPassword,
      endpoint: wifiEndpoint,
      totalFiles: 2,
    );
    notifyListeners();
    return wifiEndpoint;
  }

  @override
  Future<bool> isOnSoftApNetwork() async => false;

  @override
  Future<bool> awaitSoftApNetwork() async => false;

  @override
  Future<List<String>> continueWifiExport() async => const <String>[];

  @override
  Future<void> cancelWifiExport() async {}

  @override
  void clearExportState() {
    exportProgress = const ExportProgress();
    notifyListeners();
  }

  void showLiveTake() {
    final reference = RecordingReference(sessionId: 'live-take');
    _current = reference;
    recording = true;
    _views[reference.key] = RecordingViewData(
      reference: reference,
      title: 'Live take',
      text: '',
      live: true,
      audioLocked: true,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _transcription.dispose();
    super.dispose();
  }
}

class _WifiSheetHarness extends StatelessWidget {
  const _WifiSheetHarness({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Builder(
          builder: (context) => TextButton(
            key: const ValueKey('open-wifi-sheet'),
            onPressed: () {
              unawaited(startWifiExport(context, controller));
            },
            child: const Text('Open sheet'),
          ),
        ),
      ),
    );
  }
}

Future<void> _pump(
  WidgetTester tester,
  Widget child,
  RecorderController controller,
  Size size,
  double scale,
) {
  return pumpLocalized(
    tester,
    child,
    locale: AppLocale.en,
    size: size,
    scale: scale,
    theme: AppTheme.light,
    controller: controller,
  );
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  required String reason,
  int maxPumps = 40,
  Duration step = const Duration(milliseconds: 20),
}) async {
  for (var i = 0; i < maxPumps; i++) {
    if (ready()) return;
    await tester.pump(step);
  }
  if (!ready()) {
    fail('timed out waiting for $reason');
  }
}

void _expectNoException(WidgetTester tester, String reason) {
  expect(tester.takeException(), isNull, reason: reason);
}

/// Matches a Tooltip widget by its full message.
///
/// The material widgets come from `material_ui`, whose Tooltip is a distinct
/// class from the framework one `find.byTooltip` checks; tooltips that opt out
/// of semantics also emit no RawTooltip semantics for that finder to read. The
/// predicate therefore checks the Tooltip message directly, so both plain and
/// semantics-excluding tooltips are verified by their full copy.
Finder _tooltipWith(String message) => find.byWidgetPredicate(
  (widget) => widget is Tooltip && widget.message == message,
  description: 'tooltip with message "$message"',
);

/// The paragraph laid out by the [Text] matched by [finder].
///
/// A [Text] inside a [SelectionArea] builds a MouseRegion above its RichText,
/// so the widget element's own render object is not always the paragraph;
/// walking down to the first [RenderParagraph] handles both shapes.
RenderParagraph _paragraphOf(WidgetTester tester, Finder finder) {
  final element = tester.element(finder);
  RenderParagraph? paragraph;
  void visit(Element node) {
    if (paragraph != null) return;
    final renderObject = node.renderObject;
    if (renderObject is RenderParagraph) {
      paragraph = renderObject;
      return;
    }
    node.visitChildren(visit);
  }

  visit(element);
  expect(
    paragraph,
    isNotNull,
    reason: 'no RenderParagraph under $finder',
  );
  return paragraph!;
}

void _expectKeyTextNotTruncated(
  WidgetTester tester,
  Finder finder, {
  required String reason,
}) {
  expect(finder, findsOneWidget, reason: reason);
  final widget = tester.widget(finder);
  expect(widget, isA<Text>(), reason: '$reason: expected a Text widget');
  final paragraph = _paragraphOf(tester, finder);
  expect(
    paragraph.didExceedMaxLines,
    isFalse,
    reason: '$reason: ${(widget as Text).data ?? ''}',
  );
}

void _expectTooltipBackedEllipsis(
  WidgetTester tester,
  Finder finder,
  String fullText, {
  required String reason,
  Finder? tooltipScope,
  bool requireTooltipAlways = true,
}) {
  expect(finder, findsOneWidget, reason: '$reason: $fullText');
  final widget = tester.widget<Text>(finder);
  expect(widget.maxLines, 1, reason: '$reason: $fullText maxLines');
  expect(
    widget.overflow,
    TextOverflow.ellipsis,
    reason: '$reason: $fullText overflow',
  );
  final paragraph = _paragraphOf(tester, finder);
  final tooltipFinder = tooltipScope == null
      ? _tooltipWith(fullText)
      : find.descendant(of: tooltipScope, matching: _tooltipWith(fullText));
  if (requireTooltipAlways || paragraph.didExceedMaxLines) {
    expect(
      tooltipFinder,
      findsOneWidget,
      reason: '$reason: tooltip carrying "$fullText"',
    );
  }
}

/// A flexible multi-line-bounded row label whose full copy is in a tooltip.
///
/// Used for local library row titles (one line at 1x, two lines at 2x) and
/// scan device row names/subtitles. Truncation is allowed because the full
/// copy is reachable through the tooltip asserted here.
void _expectTooltipWrappedFlexibleText(
  WidgetTester tester,
  Finder finder,
  String fullText, {
  required Finder tooltipScope,
  required String reason,
}) {
  expect(finder, findsOneWidget, reason: '$reason: $fullText');
  final widget = tester.widget<Text>(finder);
  expect(widget.maxLines, isNotNull, reason: '$reason: maxLines');
  expect(widget.overflow, TextOverflow.ellipsis, reason: '$reason: overflow');
  expect(
    find.descendant(of: tooltipScope, matching: _tooltipWith(fullText)),
    findsOneWidget,
    reason: '$reason: tooltip carrying "$fullText"',
  );
}

/// StatusPill keeps a single-line label; its narrow slot may ellipsize.
void _expectStatusPillClamped(
  WidgetTester tester,
  Finder finder, {
  required String reason,
}) {
  expect(finder, findsOneWidget, reason: reason);
  final widget = tester.widget<Text>(finder);
  expect(widget.maxLines, 1, reason: '$reason maxLines');
  expect(widget.softWrap, isFalse, reason: '$reason softWrap');
  expect(widget.overflow, TextOverflow.ellipsis, reason: '$reason overflow');
  expect(tester.renderObject<RenderParagraph>(finder), isNotNull);
}

void _expectRectInside(Rect rect, Size screenSize, String reason) {
  const tolerance = 0.5;
  expect(
    rect.left,
    greaterThanOrEqualTo(-tolerance),
    reason: '$reason left=${rect.left}',
  );
  expect(
    rect.top,
    greaterThanOrEqualTo(-tolerance),
    reason: '$reason top=${rect.top}',
  );
  expect(
    rect.right,
    lessThanOrEqualTo(screenSize.width + tolerance),
    reason: '$reason right=${rect.right} > ${screenSize.width}',
  );
  expect(
    rect.bottom,
    lessThanOrEqualTo(screenSize.height + tolerance),
    reason: '$reason bottom=${rect.bottom} > ${screenSize.height}',
  );
}

bool _rectInsideScreen(Rect rect, Size screenSize) {
  const tolerance = 0.5;
  return rect.left >= -tolerance &&
      rect.top >= -tolerance &&
      rect.right <= screenSize.width + tolerance &&
      rect.bottom <= screenSize.height + tolerance;
}

/// Scrolls only vertical ancestors to bring [finder] into view.
///
/// `tester.ensureVisible` also scrolls the horizontal PageView behind the
/// library tabs, which switches the visible tab and its controller index.
/// Vertical-only scrolling keeps the library tab and its selection state
/// stable, and widgets that already fit are not scrolled at all.
Future<bool> _scrollVerticallyToward(
  WidgetTester tester,
  Finder finder,
) async {
  final element = tester.element(finder);
  ScrollableState? vertical;
  element.visitAncestorElements((ancestor) {
    if (ancestor is StatefulElement) {
      final state = ancestor.state;
      if (state is ScrollableState &&
          (state.axisDirection == AxisDirection.down ||
              state.axisDirection == AxisDirection.up)) {
        vertical = state;
        return false;
      }
    }
    return true;
  });
  final scrollable = vertical;
  final renderObject = element.renderObject;
  if (scrollable == null || renderObject == null) return false;
  final position = scrollable.position;
  final before = position.pixels;
  await position.ensureVisible(
    renderObject,
    alignment: 0.5,
    alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
  );
  if (position.pixels != before) return true;
  await position.ensureVisible(
    renderObject,
    alignment: 0.5,
    alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
  );
  return position.pixels != before;
}

Future<void> _expectInsideScreenAfterEnsureVisible(
  WidgetTester tester,
  Finder finder, {
  required Size screenSize,
  required String reason,
}) async {
  expect(finder, findsOneWidget, reason: reason);
  for (var attempt = 0; attempt < 4; attempt++) {
    if (_rectInsideScreen(tester.getRect(finder), screenSize)) break;
    if (!await _scrollVerticallyToward(tester, finder)) break;
    await tester.pump();
  }
  _expectRectInside(tester.getRect(finder), screenSize, reason);
}

bool? _expectedSegmentedFor(String scenario) {
  if (scenario == '1120x560') return true;
  if (scenario == '320x740@2x') return false;
  return null;
}

T _segmentValueForLabel<T>(AdaptiveSegmented<T> widget, String label) {
  for (final segment in widget.segments) {
    final labelWidget = segment.label;
    if (labelWidget is Text && (labelWidget.data ?? '') == label) {
      return segment.value;
    }
  }
  fail('missing segment label "$label"');
}

Future<void> _verifyAdaptiveSegmented<T>(
  WidgetTester tester, {
  required String scenario,
  required String state,
  required Size screenSize,
  required List<String> labels,
  required String initialSelectedLabel,
  required String optionToSelect,
  required String selectedLabelAfter,
  String? controlKeyName,
  Finder? adaptiveOverride,
  bool? expectedSegmentedOverride,
  Future<void> Function()? verifyAfterSelect,
}) async {
  final expectedSegmented =
      expectedSegmentedOverride ?? _expectedSegmentedFor(scenario);
  final reason = '$scenario $state';
  final adaptive = adaptiveOverride ?? find.byType(AdaptiveSegmented<T>);
  expect(adaptive, findsOneWidget, reason: '$reason AdaptiveSegmented<$T>');
  final adaptiveWidget = tester.widget<AdaptiveSegmented<T>>(adaptive);
  final actualLabels = <String>[];
  for (final segment in adaptiveWidget.segments) {
    final labelWidget = segment.label;
    expect(labelWidget, isA<Text>(), reason: '$reason segment label');
    actualLabels.add((labelWidget! as Text).data ?? '');
  }
  expect(actualLabels, labels, reason: '$reason segment labels');
  final initialValue = _segmentValueForLabel(
    adaptiveWidget,
    initialSelectedLabel,
  );
  expect(
    adaptiveWidget.selected,
    contains(initialValue),
    reason: '$reason initial selection $initialSelectedLabel',
  );

  final segmentedFinder = find.descendant(
    of: adaptive,
    matching: find.byWidgetPredicate((widget) => widget is SegmentedButton<T>),
  );
  final popupFinder = find.descendant(
    of: adaptive,
    matching: find.byWidgetPredicate((widget) => widget is PopupMenuButton<T>),
  );
  final hasSegmented = segmentedFinder.evaluate().isNotEmpty;
  final hasPopup = popupFinder.evaluate().isNotEmpty;
  expect(
    hasSegmented != hasPopup,
    isTrue,
    reason: '$reason must render exactly one adaptive control',
  );
  expect(
    hasSegmented ? segmentedFinder : popupFinder,
    findsOneWidget,
    reason: '$reason inner control',
  );
  if (expectedSegmented != null) {
    expect(
      hasSegmented,
      expectedSegmented,
      reason:
          '$reason expected ${expectedSegmented ? 'SegmentedButton' : 'PopupMenuButton'}',
    );
  }
  final controlFinder = hasSegmented ? segmentedFinder : popupFinder;
  if (controlKeyName != null) {
    final keyed = find.descendant(
      of: adaptive,
      matching: find.byKey(ValueKey(controlKeyName)),
    );
    expect(
      keyed,
      findsOneWidget,
      reason: '$reason control key $controlKeyName',
    );
    final keyedWidget = tester.widget(keyed);
    expect(
      hasSegmented
          ? keyedWidget is SegmentedButton<T>
          : keyedWidget is PopupMenuButton<T>,
      isTrue,
      reason: '$reason control key must sit on the rendered control',
    );
  }
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    adaptive,
    screenSize: screenSize,
    reason: '$reason AdaptiveSegmented',
  );
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    controlFinder,
    screenSize: screenSize,
    reason: '$reason rendered control',
  );

  if (hasSegmented) {
    final segmentedWidget = tester.widget<SegmentedButton<T>>(controlFinder);
    expect(
      segmentedWidget.selected,
      contains(initialValue),
      reason: '$reason SegmentedButton initial selection',
    );
    for (final label in labels) {
      final labelFinder = find.descendant(
        of: adaptive,
        matching: find.text(label),
      );
      _expectKeyTextNotTruncated(
        tester,
        labelFinder,
        reason: '$reason segment label "$label"',
      );
      _expectRectInside(
        tester.getRect(labelFinder),
        screenSize,
        '$reason segment label "$label"',
      );
    }
    final optionFinder = find.descendant(
      of: adaptive,
      matching: find.text(optionToSelect),
    );
    expect(
      optionFinder,
      findsOneWidget,
      reason: '$reason segment option "$optionToSelect"',
    );
    await tester.ensureVisible(optionFinder);
    await tester.pump();
    await tester.tap(optionFinder);
    await tester.pumpAndSettle();
    _expectNoException(tester, '$reason segmented select');

    final updatedAdaptive =
        adaptiveOverride ?? find.byType(AdaptiveSegmented<T>);
    expect(updatedAdaptive, findsOneWidget, reason: '$reason rebuilt adaptive');
    final updatedWidget = tester.widget<AdaptiveSegmented<T>>(updatedAdaptive);
    final afterValue = _segmentValueForLabel(
      updatedWidget,
      selectedLabelAfter,
    );
    expect(
      updatedWidget.selected,
      contains(afterValue),
      reason: '$reason selection after choosing $selectedLabelAfter',
    );
    final afterLabel = find.descendant(
      of: updatedAdaptive,
      matching: find.text(selectedLabelAfter),
    );
    _expectKeyTextNotTruncated(
      tester,
      afterLabel,
      reason: '$reason segmented label after selection "$selectedLabelAfter"',
    );
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      updatedAdaptive,
      screenSize: screenSize,
      reason: '$reason AdaptiveSegmented after selection',
    );
    if (verifyAfterSelect != null) {
      await verifyAfterSelect();
    }
    return;
  }

  final popupWidget = tester.widget<PopupMenuButton<T>>(controlFinder);
  expect(popupWidget.enabled, isTrue, reason: '$reason popup enabled');
  final triggerLabel = find.descendant(
    of: adaptive,
    matching: find.text(initialSelectedLabel),
  );
  _expectTooltipBackedEllipsis(
    tester,
    triggerLabel,
    initialSelectedLabel,
    tooltipScope: adaptive,
    reason: '$reason popup trigger',
  );
  await tester.tap(controlFinder);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$reason popup open');

  final items = find.byWidgetPredicate((widget) => widget is PopupMenuItem<T>);
  expect(
    items,
    findsNWidgets(adaptiveWidget.segments.length),
    reason: '$reason popup item count',
  );
  for (var i = 0; i < adaptiveWidget.segments.length; i++) {
    final itemFinder = items.at(i);
    final itemWidget = tester.widget<PopupMenuItem<T>>(itemFinder);
    expect(
      itemWidget.value,
      adaptiveWidget.segments[i].value,
      reason: '$reason popup item $i value',
    );
    expect(itemWidget.enabled, isTrue, reason: '$reason popup item $i enabled');
    final itemLabel = find.descendant(
      of: itemFinder,
      matching: find.text(labels[i]),
    );
    _expectKeyTextNotTruncated(
      tester,
      itemLabel,
      reason: '$reason popup item "${labels[i]}"',
    );
    _expectRectInside(
      tester.getRect(itemFinder),
      screenSize,
      '$reason popup item "${labels[i]}"',
    );
  }

  final optionFinder = find.descendant(
    of: items,
    matching: find.text(optionToSelect),
  );
  expect(
    optionFinder,
    findsOneWidget,
    reason: '$reason popup option "$optionToSelect"',
  );
  await tester.tap(optionFinder);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$reason popup select');
  expect(
    find.byWidgetPredicate((widget) => widget is PopupMenuItem<T>),
    findsNothing,
    reason: '$reason popup closed after selection',
  );

  final updatedAdaptive =
      adaptiveOverride ?? find.byType(AdaptiveSegmented<T>);
  expect(updatedAdaptive, findsOneWidget, reason: '$reason rebuilt adaptive');
  final updatedWidget = tester.widget<AdaptiveSegmented<T>>(updatedAdaptive);
  final afterValue = _segmentValueForLabel(updatedWidget, selectedLabelAfter);
  expect(
    updatedWidget.selected,
    contains(afterValue),
    reason: '$reason selection after choosing $selectedLabelAfter',
  );
  final afterLabel = find.descendant(
    of: updatedAdaptive,
    matching: find.text(selectedLabelAfter),
  );
  _expectTooltipBackedEllipsis(
    tester,
    afterLabel,
    selectedLabelAfter,
    tooltipScope: updatedAdaptive,
    reason: '$reason popup trigger after selection',
  );
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    updatedAdaptive,
    screenSize: screenSize,
    reason: '$reason AdaptiveSegmented after selection',
  );
  if (verifyAfterSelect != null) {
    await verifyAfterSelect();
  }
}

Finder _settingsScrollable() => find
    .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
    .first;

Future<void> _scrollSettingsTo(WidgetTester tester, Finder target) async {
  final scrollable = _settingsScrollable();
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      target,
      400,
      scrollable: scrollable,
      maxScrolls: 120,
    );
  } else {
    await tester.ensureVisible(target);
  }
  await tester.pump();
}

String _textFieldText(WidgetTester tester, String keyName) {
  final field = find.descendant(
    of: find.byKey(ValueKey(keyName)),
    matching: find.byType(TextField),
  );
  expect(field, findsOneWidget, reason: 'TextField under $keyName');
  return tester.widget<TextField>(field).controller!.text;
}

void _expectWorkbenchHeaderIdentity(
  WidgetTester tester,
  Finder header,
  AppLocalizations en, {
  required String deviceName,
  required String reason,
}) {
  _expectTooltipBackedEllipsis(
    tester,
    find.descendant(of: header, matching: find.text(en.homeWorkbenchTitle)),
    en.homeWorkbenchTitle,
    tooltipScope: header,
    reason: '$reason header title',
  );
  _expectTooltipBackedEllipsis(
    tester,
    find.descendant(of: header, matching: find.text(deviceName)),
    deviceName,
    tooltipScope: header,
    reason: '$reason header device',
  );
}

void _expectWorkbenchHeaderStatusLine(
  WidgetTester tester,
  Finder header,
  String fullText, {
  required String reason,
}) {
  final finder = find.descendant(of: header, matching: find.text(fullText));
  _expectTooltipBackedEllipsis(
    tester,
    finder,
    fullText,
    tooltipScope: header,
    requireTooltipAlways: false,
    reason: reason,
  );
}

Future<void> _verifyEmptyLibrary(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  Size size,
  double scale,
) async {
  final c = _MatrixController();
  addTearDown(c.dispose);
  await _pump(tester, const AppShell(), c, size, scale);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario empty initial');

  final header = find.byKey(const ValueKey('workbench-header'));
  expect(header, findsOneWidget, reason: '$scenario empty header');
  expect(
    tester.getSize(header).height,
    68,
    reason: '$scenario empty header height',
  );
  _expectWorkbenchHeaderIdentity(
    tester,
    header,
    en,
    deviceName: en.commonNoDeviceConnected,
    reason: '$scenario empty',
  );
  _expectWorkbenchHeaderStatusLine(
    tester,
    header,
    en.homeScanToFindDevice,
    reason: '$scenario empty status line',
  );

  final mode = AppBreakpoints.navigationModeFor(size.width);
  expect(
    find.byKey(const ValueKey('app-sidebar')),
    mode == AppNavigationMode.sidebar ? findsOneWidget : findsNothing,
    reason: '$scenario empty sidebar',
  );
  expect(
    find.byKey(const ValueKey('app-navigation-rail')),
    mode == AppNavigationMode.rail ? findsOneWidget : findsNothing,
    reason: '$scenario empty rail',
  );
  expect(
    find.byKey(const ValueKey('bottom-navigation-bar')),
    mode == AppNavigationMode.bottom ? findsOneWidget : findsNothing,
    reason: '$scenario empty bottom nav',
  );
  for (final key in const ['nav-home', 'nav-device', 'nav-settings']) {
    expect(find.byKey(ValueKey(key)), findsOneWidget, reason: '$scenario $key');
  }

  expect(find.byKey(const ValueKey('workbench-scan')), findsOneWidget);
  expect(
    find.descendant(of: header, matching: _tooltipWith(en.commonScan)),
    findsOneWidget,
    reason: '$scenario empty scan tooltip',
  );
  expect(
    find.byKey(const ValueKey('workbench-record-control')),
    findsOneWidget,
  );
  expect(
    find.descendant(
      of: header,
      matching: _tooltipWith(en.menuStartRecording),
    ),
    findsOneWidget,
    reason: '$scenario empty record tooltip',
  );
  final headerRecordLabel = find.descendant(
    of: header,
    matching: find.text(en.menuStartRecording),
  );
  if (headerRecordLabel.evaluate().isNotEmpty) {
    _expectTooltipBackedEllipsis(
      tester,
      headerRecordLabel,
      en.menuStartRecording,
      tooltipScope: header,
      reason: '$scenario empty record label',
    );
  }

  _expectKeyTextNotTruncated(
    tester,
    find.text(en.libraryLocalEmptyTitle),
    reason: '$scenario empty hint title',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.libraryLocalEmptyBody),
    reason: '$scenario empty hint body',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: find.byKey(const ValueKey('empty-start-record')),
      matching: find.text(en.menuStartRecording),
    ),
    reason: '$scenario empty start button label',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: find.byKey(const ValueKey('empty-show-device')),
      matching: find.text(en.libraryViewDeviceTab),
    ),
    reason: '$scenario empty device-tab button label',
  );

  for (final key in const [
    'workbench-record-control',
    'workbench-scan',
    'empty-start-record',
    'empty-show-device',
  ]) {
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      find.byKey(ValueKey(key)),
      screenSize: size,
      reason: '$scenario empty $key',
    );
  }

  if (size.width >= AppBreakpoints.medium) {
    expect(
      find.byKey(const ValueKey('workbench-detail-empty')),
      findsOneWidget,
      reason: '$scenario empty detail pane',
    );
    _expectKeyTextNotTruncated(
      tester,
      find.text(en.homeDetailEmptyTitle),
      reason: '$scenario empty detail title',
    );
    _expectKeyTextNotTruncated(
      tester,
      find.text(en.homeDetailEmptyBody),
      reason: '$scenario empty detail body',
    );
  } else {
    expect(
      find.byKey(const ValueKey('workbench-detail-pane')),
      findsNothing,
      reason: '$scenario empty narrow detail pane',
    );
  }
  _expectNoException(tester, '$scenario empty done');
}

Future<void> _verifyLiveRecording(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  Size size,
  double scale,
) async {
  final c = _MatrixController()
    ..connected = true
    ..activeDevice = ScannedDevice(
      id: 'A',
      name: 'soundcore Work',
      rssi: -40,
      isD3200: true,
    );
  c.showLiveTake();
  addTearDown(c.dispose);
  await _pump(tester, const AppShell(), c, size, scale);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario live initial');

  final header = find.byKey(const ValueKey('workbench-header'));
  expect(header, findsOneWidget, reason: '$scenario live header');
  expect(
    tester.getSize(header).height,
    68,
    reason: '$scenario live header height',
  );
  _expectWorkbenchHeaderIdentity(
    tester,
    header,
    en,
    deviceName: 'soundcore Work',
    reason: '$scenario live',
  );

  final pill = find.byKey(const ValueKey('workbench-take-pill'));
  expect(pill, findsOneWidget, reason: '$scenario live pill');
  final pillLabel = find.descendant(
    of: pill,
    matching: find.text(en.statusRecording),
  );
  _expectStatusPillClamped(
    tester,
    pillLabel,
    reason: '$scenario live pill label',
  );
  expect(
    find.byKey(const ValueKey('workbench-record-control')),
    findsNothing,
    reason: '$scenario live record replaced by pill',
  );
  expect(
    find.byKey(const ValueKey('workbench-scan')),
    findsNothing,
    reason: '$scenario live scan hidden while connected',
  );

  final wide = size.width >= AppBreakpoints.medium;
  if (!wide) {
    expect(
      find.byKey(const ValueKey('workbench-detail-pane')),
      findsNothing,
      reason: '$scenario live narrow detail pane',
    );
    final bar = find.byKey(const ValueKey('active-recording-bar'));
    expect(bar, findsOneWidget, reason: '$scenario live active bar');
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      bar,
      screenSize: size,
      reason: '$scenario live active bar',
    );
    final barLabel = find.byKey(const ValueKey('active-recording-bar-label'));
    expect(barLabel, findsOneWidget, reason: '$scenario live bar label');
    expect(
      tester.widget<Text>(barLabel).data,
      en.recordingBarLiveOpen,
      reason: '$scenario live bar label copy',
    );
    _expectKeyTextNotTruncated(
      tester,
      barLabel,
      reason: '$scenario live bar label',
    );
    expect(
      find.byKey(const ValueKey('recording-detail-live-hero')),
      findsNothing,
      reason: '$scenario live narrow hero',
    );
    final pause = find.byKey(const ValueKey('active-recording-bar-pause'));
    final stop = find.byKey(const ValueKey('active-recording-bar-stop'));
    expect(pause, findsOneWidget, reason: '$scenario live bar pause');
    expect(stop, findsOneWidget, reason: '$scenario live bar stop');
    expect(_tooltipWith(en.menuPauseRecording), findsOneWidget);
    expect(_tooltipWith(en.menuStopRecording), findsOneWidget);
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      pause,
      screenSize: size,
      reason: '$scenario live bar pause',
    );
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      stop,
      screenSize: size,
      reason: '$scenario live bar stop',
    );
  } else {
    expect(
      find.byKey(const ValueKey('active-recording-bar')),
      findsNothing,
      reason: '$scenario live wide bar hidden',
    );
    final pane = find.byKey(const ValueKey('workbench-detail-pane'));
    expect(pane, findsOneWidget, reason: '$scenario live detail pane');
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      pane,
      screenSize: size,
      reason: '$scenario live detail pane',
    );
    final hero = find.byKey(const ValueKey('recording-detail-live-hero'));
    expect(hero, findsOneWidget, reason: '$scenario live hero');
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      hero,
      screenSize: size,
      reason: '$scenario live hero',
    );
    _expectTooltipBackedEllipsis(
      tester,
      find.descendant(of: hero, matching: find.text('Live take')),
      'Live take',
      tooltipScope: hero,
      reason: '$scenario live hero title',
    );
    final pause = find.byKey(const ValueKey('pause-recording'));
    final stop = find.byKey(const ValueKey('stop-recording'));
    expect(pause, findsOneWidget, reason: '$scenario live hero pause');
    expect(stop, findsOneWidget, reason: '$scenario live hero stop');
    expect(_tooltipWith(en.detailPause), findsOneWidget);
    expect(_tooltipWith(en.detailEnd), findsOneWidget);
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      pause,
      screenSize: size,
      reason: '$scenario live hero pause',
    );
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      stop,
      screenSize: size,
      reason: '$scenario live hero stop',
    );
  }
  _expectNoException(tester, '$scenario live done');
}

Future<void> _scrollLocalRowIntoView(WidgetTester tester, Finder row) async {
  final refresh = find.byKey(const ValueKey('local-recordings-refresh'));
  final scrollable = find
      .descendant(of: refresh, matching: find.byType(Scrollable))
      .first;
  if (row.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      row,
      150,
      scrollable: scrollable,
      maxScrolls: 30,
    );
  } else {
    await tester.ensureVisible(row);
  }
  await tester.pumpAndSettle();
}

Future<void> _verifySelection(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  Size size,
  double scale,
) async {
  const alpha = '/tmp/1783917051_Alpha.opus';
  const beta = '/tmp/1783917052_Beta.opus';
  const gamma = '/tmp/1783917053_Gamma.opus';
  final c = _MatrixController()..exportedPaths = <String>[gamma, beta, alpha];
  addTearDown(c.dispose);
  await _pump(tester, const AppShell(), c, size, scale);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario selection initial');

  final header = find.byKey(const ValueKey('workbench-header'));
  expect(header, findsOneWidget, reason: '$scenario selection header');
  _expectWorkbenchHeaderIdentity(
    tester,
    header,
    en,
    deviceName: en.commonNoDeviceConnected,
    reason: '$scenario selection',
  );
  _expectWorkbenchHeaderStatusLine(
    tester,
    header,
    en.homeScanToFindDevice,
    reason: '$scenario selection status line',
  );

  final selectToggle = find.byKey(const ValueKey('local-select-toggle'));
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    selectToggle,
    screenSize: size,
    reason: '$scenario selection select toggle',
  );
  await tester.tap(selectToggle);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario selection mode');

  final toolbar = find.byKey(const ValueKey('recording-selection-toolbar'));
  expect(toolbar, findsOneWidget, reason: '$scenario selection toolbar');

  Future<void> selectRow(String path, String title) async {
    final row = find.byKey(ValueKey('recording-row-$path'));
    await _scrollLocalRowIntoView(tester, row);
    expect(row, findsOneWidget, reason: '$scenario selection row $title');
    final titleText = find.descendant(of: row, matching: find.text(title));
    _expectTooltipWrappedFlexibleText(
      tester,
      titleText,
      title,
      tooltipScope: row,
      reason: '$scenario selection row $title title',
    );
    await tester.tap(row);
    await tester.pumpAndSettle();
    _expectNoException(tester, '$scenario selection tap $title');
  }

  await selectRow(alpha, 'Alpha');
  await selectRow(beta, 'Beta');

  await _expectInsideScreenAfterEnsureVisible(
    tester,
    toolbar,
    screenSize: size,
    reason: '$scenario selection toolbar',
  );
  final countTooltip = find.descendant(
    of: toolbar,
    matching: _tooltipWith(en.librarySelectedCount(2)),
  );
  expect(
    countTooltip,
    findsOneWidget,
    reason: '$scenario selection count tooltip',
  );
  final countText = find.descendant(
    of: toolbar,
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is Text &&
          (widget.data == en.librarySelectedCount(2) ||
              widget.data == en.librarySelectedCountShort(2)),
    ),
  );
  expect(countText, findsOneWidget, reason: '$scenario selection count');
  final countWidget = tester.widget<Text>(countText);
  expect(countWidget.maxLines, 1, reason: '$scenario selection count maxLines');
  expect(
    countWidget.overflow,
    TextOverflow.ellipsis,
    reason: '$scenario selection count overflow',
  );

  final rename = find.byKey(const ValueKey('local-rename-selected'));
  final save = _tooltipWith(en.librarySaveSelected);
  final delete = _tooltipWith(en.libraryDeleteSelected);
  final cancel = _tooltipWith(en.libraryCancelSelection);
  expect(rename, findsOneWidget, reason: '$scenario selection rename');
  expect(save, findsOneWidget, reason: '$scenario selection save');
  expect(delete, findsOneWidget, reason: '$scenario selection delete');
  expect(cancel, findsOneWidget, reason: '$scenario selection cancel');
  for (final entry in <(String, Finder)>[
    ('rename', rename),
    ('save', save),
    ('delete', delete),
    ('cancel', cancel),
  ]) {
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      entry.$2,
      screenSize: size,
      reason: '$scenario selection ${entry.$1}',
    );
  }

  await tester.tap(delete);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario selection dialog open');
  final dialog = find.byType(AlertDialog);
  expect(dialog, findsOneWidget, reason: '$scenario selection dialog');
  final dialogSurface = find
      .descendant(of: dialog, matching: find.byType(Material))
      .first;
  _expectRectInside(
    tester.getRect(dialogSurface),
    size,
    '$scenario selection dialog surface',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: dialog,
      matching: find.text(en.libraryDeleteLocalBatchTitle),
    ),
    reason: '$scenario selection dialog title',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: dialog,
      matching: find.text(en.libraryDeleteLocalBatchBody(2)),
    ),
    reason: '$scenario selection dialog body',
  );
  final dialogCancel = find.widgetWithText(TextButton, en.commonCancel);
  final dialogDelete = find.widgetWithText(TextButton, en.libraryDelete);
  expect(dialogCancel, findsOneWidget, reason: '$scenario dialog cancel');
  expect(dialogDelete, findsOneWidget, reason: '$scenario dialog delete');
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    dialogCancel,
    screenSize: size,
    reason: '$scenario selection dialog cancel',
  );
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    dialogDelete,
    screenSize: size,
    reason: '$scenario selection dialog delete',
  );
  await tester.tap(dialogCancel);
  await tester.pumpAndSettle();
  expect(
    find.byType(AlertDialog),
    findsNothing,
    reason: '$scenario selection dialog closed',
  );
  _expectNoException(tester, '$scenario selection done');
}

void _ignoreMatrixLog(String message) {}

class _MatrixTransferPlatform implements ModelTransferPlatform {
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

class _MatrixModelStore extends TranscriptionModelStore {
  _MatrixModelStore() : super(platform: _MatrixTransferPlatform());

  @override
  Future<void> refresh() async {}

  @override
  TranscriptionModelState stateFor(String modelId) {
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
  Future<void> download(TranscriptionModel model, {String? mirrorUrl}) async {}

  @override
  Future<void> cancel(String modelId) async {}

  @override
  Future<void> deleteModel(String modelId) async {}
}

class _MatrixEngineService extends TranscriptionEngineService {
  _MatrixEngineService()
    : _health = ValueNotifier<TranscriptionEngineHealth>(
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.stopped,
        ),
      ),
      super.forTesting(logSink: _ignoreMatrixLog);

  final ValueNotifier<TranscriptionEngineHealth> _health;

  @override
  ValueListenable<TranscriptionEngineHealth> get health => _health;

  @override
  Future<void> releaseNow() async {
    _health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.stopped,
    );
  }
}

String _expectedMatrixModelSize(int bytes) {
  const int mib = 1024 * 1024;
  const int gib = 1024 * mib;
  if (bytes >= gib) {
    return '${(bytes / gib).toStringAsFixed(2)} GiB';
  }
  return '${(bytes / mib).round()} MiB';
}

void _expectAutoSwitchCopy(
  WidgetTester tester,
  AppLocalizations en, {
  required String scenario,
  required String stateLabel,
  required String reason,
}) {
  final auto = find.byKey(const ValueKey('settings-asr-auto-switch'));
  expect(auto, findsOneWidget, reason: '$scenario $stateLabel auto switch');
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(of: auto, matching: find.text(en.asrSettingsSwitchTitle)),
    reason: '$scenario $stateLabel auto title',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(of: auto, matching: find.text(en.settingsAsrAutoSubtitle)),
    reason: '$scenario $stateLabel auto subtitle',
  );
  final sw = tester.widget<Switch>(
    find.descendant(of: auto, matching: find.byType(Switch)),
  );
  expect(sw.onChanged, isNull, reason: '$scenario $stateLabel auto disabled');
  expect(sw.value, isFalse, reason: '$scenario $stateLabel auto value');
  final reasonFinder = find.byKey(const ValueKey('settings-asr-auto-reason'));
  expect(reasonFinder, findsOneWidget, reason: '$scenario $stateLabel auto reason');
  expect(
    tester.widget<Text>(reasonFinder).data,
    reason,
    reason: '$scenario $stateLabel auto reason text',
  );
  _expectKeyTextNotTruncated(
    tester,
    reasonFinder,
    reason: '$scenario $stateLabel auto reason layout',
  );
}

Future<void> _verifyProfileEditorDialog(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  String stateLabel,
  Size size,
) async {
  final edit = find.byKey(
    const ValueKey(
      'settings-asr-profile-edit-${_MatrixController.cloudProfileId}',
    ),
  );
  expect(edit, findsOneWidget, reason: '$scenario $stateLabel edit action');
  await tester.ensureVisible(edit);
  await tester.pump();
  await tester.tap(edit);
  await tester.pumpAndSettle();
  final dialog = find.byKey(const ValueKey('settings-asr-profile-dialog'));
  expect(dialog, findsOneWidget, reason: '$scenario $stateLabel editor dialog');
  _expectNoException(tester, '$scenario $stateLabel editor opened');
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: dialog,
      matching: find.text(en.settingsAsrEditProfileTitle),
    ),
    reason: '$scenario $stateLabel editor title',
  );

  final labelField = find.descendant(
    of: dialog,
    matching: find.byKey(const ValueKey('settings-asr-label')),
  );
  expect(labelField, findsOneWidget, reason: '$scenario $stateLabel name field');
  _expectTooltipBackedEllipsis(
    tester,
    find.descendant(
      of: labelField,
      matching: find.text(en.settingsAsrProfileLabel),
    ),
    en.settingsAsrProfileLabel,
    tooltipScope: labelField,
    reason: '$scenario $stateLabel editor name label',
  );
  expect(
    _textFieldText(tester, 'settings-asr-label'),
    'OpenAI',
    reason: '$scenario $stateLabel editor name value',
  );

  final apiKeyField = find.descendant(
    of: dialog,
    matching: find.byKey(const ValueKey('settings-asr-api-key')),
  );
  expect(apiKeyField, findsOneWidget, reason: '$scenario $stateLabel key field');
  _expectTooltipBackedEllipsis(
    tester,
    find.descendant(of: apiKeyField, matching: find.text(en.settingsAsrSecretKey)),
    en.settingsAsrSecretKey,
    tooltipScope: apiKeyField,
    reason: '$scenario $stateLabel editor key label',
  );

  final modelField = find.descendant(
    of: dialog,
    matching: find.byKey(const ValueKey('settings-asr-model')),
  );
  expect(modelField, findsOneWidget, reason: '$scenario $stateLabel model field');
  _expectTooltipBackedEllipsis(
    tester,
    find.descendant(
      of: modelField,
      matching: find.text(en.asrSettingsModelLabel),
    ),
    en.asrSettingsModelLabel,
    tooltipScope: modelField,
    reason: '$scenario $stateLabel editor model label',
  );

  final privacy = find.byKey(const ValueKey('settings-asr-privacy'));
  expect(privacy, findsOneWidget, reason: '$scenario $stateLabel privacy row');
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: privacy,
      matching: find.text(en.settingsAsrPrivacyShort('api.example.com')),
    ),
    reason: '$scenario $stateLabel editor privacy line',
  );
  expect(
    find.byKey(const ValueKey('settings-asr-privacy-link')),
    findsNothing,
    reason: '$scenario $stateLabel custom endpoint hides privacy link',
  );

  final testButton = find.byKey(const ValueKey('settings-asr-test'));
  final saveButton = find.byKey(const ValueKey('settings-asr-save'));
  expect(testButton, findsOneWidget, reason: '$scenario $stateLabel test button');
  expect(saveButton, findsOneWidget, reason: '$scenario $stateLabel save button');
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: testButton,
      matching: find.text(en.asrSettingsTestAction),
    ),
    reason: '$scenario $stateLabel test button label',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: saveButton,
      matching: find.text(en.asrSettingsSaveAction),
    ),
    reason: '$scenario $stateLabel save button label',
  );
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    testButton,
    screenSize: size,
    reason: '$scenario $stateLabel test button',
  );
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    saveButton,
    screenSize: size,
    reason: '$scenario $stateLabel save button',
  );

  final advanced = find.byKey(const ValueKey('settings-asr-advanced-toggle'));
  expect(advanced, findsOneWidget, reason: '$scenario $stateLabel advanced');
  await tester.ensureVisible(advanced);
  await tester.pump();
  await tester.tap(advanced);
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario $stateLabel advanced expanded');

  for (final (keyName, label) in <(String, String)>[
    ('settings-asr-base-url', en.asrSettingsBaseUrlLabel),
    ('settings-asr-language', en.asrSettingsLanguageLabel),
    ('settings-asr-chunk-seconds', en.asrSettingsChunkLabel),
    ('settings-asr-timeout-ms', en.asrSettingsTimeoutLabel),
  ]) {
    final field = find.byKey(ValueKey(keyName));
    expect(
      field,
      findsOneWidget,
      reason: '$scenario $stateLabel editor field $keyName',
    );
    _expectTooltipBackedEllipsis(
      tester,
      find.descendant(of: field, matching: find.text(label)),
      label,
      tooltipScope: field,
      reason: '$scenario $stateLabel editor label $keyName',
    );
  }
  expect(
    _textFieldText(tester, 'settings-asr-base-url'),
    'https://api.example.com',
    reason: '$scenario $stateLabel editor base URL value',
  );
  expect(
    _textFieldText(tester, 'settings-asr-model'),
    'gpt-transcribe',
    reason: '$scenario $stateLabel editor model value',
  );

  await _verifyAdaptiveSegmented<AsrMode>(
    tester,
    scenario: scenario,
    state: '$stateLabel ASR mode',
    screenSize: size,
    labels: <String>[
      en.asrConfigModeAuto,
      en.asrConfigModeStream,
      en.asrConfigModeBatch,
    ],
    initialSelectedLabel: en.asrConfigModeAuto,
    optionToSelect: en.asrConfigModeStream,
    selectedLabelAfter: en.asrConfigModeStream,
    controlKeyName: 'settings-asr-mode',
  );
  await _verifyAdaptiveSegmented<AsrApiProtocol>(
    tester,
    scenario: scenario,
    state: '$stateLabel ASR protocol',
    screenSize: size,
    labels: <String>[en.asrConfigProtocolOpenAi, en.asrConfigProtocolInference],
    initialSelectedLabel: en.asrConfigProtocolOpenAi,
    optionToSelect: en.asrConfigProtocolInference,
    selectedLabelAfter: en.asrConfigProtocolInference,
    controlKeyName: 'settings-asr-protocol',
    verifyAfterSelect: () async {
      final hint = find.byKey(const ValueKey('settings-asr-protocol-hint'));
      expect(hint, findsOneWidget, reason: '$scenario $stateLabel protocol hint');
      expect(
        tester.widget<Text>(hint).data,
        en.asrSettingsProtocolHint,
        reason: '$scenario $stateLabel protocol hint text',
      );
      _expectKeyTextNotTruncated(
        tester,
        hint,
        reason: '$scenario $stateLabel protocol hint layout',
      );
    },
  );
  _expectNoException(tester, '$scenario $stateLabel editor advanced');

  await tester.tap(find.byKey(const ValueKey('settings-asr-dialog-close')));
  await tester.pumpAndSettle();
  expect(dialog, findsNothing, reason: '$scenario $stateLabel editor closed');

}

Future<void> _verifySettings(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  Size size,
  double scale, {
  required bool configured,
  required File bridgeLogFile,
}) async {
  final c = _MatrixController(asrConfigured: configured);
  addTearDown(c.dispose);
  final store = _MatrixModelStore();
  final engine = _MatrixEngineService();
  final stateLabel = configured
      ? 'settings configured'
      : 'settings unconfigured';
  await _pump(
    tester,
    SettingsScreen(
      key: UniqueKey(),
      bridgeLogFile: bridgeLogFile,
      transcriptionModelStore: store,
      transcriptionEngineService: engine,
    ),
    c,
    size,
    scale,
  );
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario $stateLabel initial');

  _expectTooltipBackedEllipsis(
    tester,
    find.descendant(
      of: find.byType(AppBar),
      matching: find.text(en.settingsPageTitle),
    ),
    en.settingsPageTitle,
    tooltipScope: find.byType(AppBar),
    reason: '$scenario $stateLabel page title',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.settingsSectionGeneral),
    reason: '$scenario $stateLabel general section',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.settingsLanguageTitle),
    reason: '$scenario $stateLabel language title',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.settingsLanguageSubtitle),
    reason: '$scenario $stateLabel language subtitle',
  );

  await _scrollSettingsTo(
    tester,
    find.byKey(const ValueKey('settings-audio-profile-group')),
  );
  await tester.pumpAndSettle();
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.profileShirtDescription),
    reason: '$scenario $stateLabel initial profile description',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.settingsAudioProfileNote),
    reason: '$scenario $stateLabel audio profile note',
  );
  await _verifyAdaptiveSegmented<AudioProfile>(
    tester,
    scenario: scenario,
    state: '$stateLabel audio profile',
    screenSize: size,
    labels: <String>[
      en.menuProfileFar,
      en.menuProfileShirt,
      en.menuProfileClose,
      en.menuProfileOff,
    ],
    initialSelectedLabel: en.menuProfileShirt,
    optionToSelect: en.menuProfileOff,
    selectedLabelAfter: en.menuProfileOff,
    verifyAfterSelect: () async {
      expect(
        c.audioProfile,
        AudioProfile.off,
        reason: '$scenario $stateLabel profile callback',
      );
      await tester.pump();
      _expectKeyTextNotTruncated(
        tester,
        find.text(en.profileOffDescription),
        reason: '$scenario $stateLabel updated profile description',
      );
    },
  );

  await _scrollSettingsTo(
    tester,
    find.byKey(const ValueKey('settings-asr-group')),
  );
  await tester.pumpAndSettle();
  final hub = find.byKey(const ValueKey('settings-asr-hub'));
  await _pumpUntil(
    tester,
    () => hub.evaluate().isNotEmpty,
    reason: '$scenario $stateLabel ASR hub',
  );
  _expectNoException(tester, '$scenario $stateLabel ASR loaded');

  final modeControl = find.byKey(const ValueKey('settings-asr-mode-choice'));
  expect(
    modeControl,
    findsOneWidget,
    reason: '$scenario $stateLabel ASR mode control',
  );
  final defaultModel = TranscriptionModelCatalog.byId(
    TranscriptionModelCatalog.defaultModelId,
  )!;
  final downloadLabel = en.settingsAsrLocalDownloadRecommended(
    defaultModel.displayName,
    _expectedMatrixModelSize(defaultModel.bytes),
  );
  final manageLabel = en.settingsAsrManageModels(
    0,
    TranscriptionModelCatalog.models.length,
  );

  Future<void> verifyLocalPanel() async {
    expect(
      find.byKey(const ValueKey('settings-asr-local-panel')),
      findsOneWidget,
      reason: '$scenario $stateLabel local panel',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-cloud-panel')),
      findsNothing,
      reason: '$scenario $stateLabel cloud hidden in local mode',
    );
    final download = find.byKey(
      const ValueKey('settings-asr-local-download-recommended'),
    );
    expect(download, findsOneWidget, reason: '$scenario $stateLabel download');
    _expectKeyTextNotTruncated(
      tester,
      find.descendant(of: download, matching: find.text(downloadLabel)),
      reason: '$scenario $stateLabel download label',
    );
    final manage = find.byKey(const ValueKey('settings-asr-manage-models'));
    expect(manage, findsOneWidget, reason: '$scenario $stateLabel manage models');
    _expectKeyTextNotTruncated(
      tester,
      find.descendant(of: manage, matching: find.text(manageLabel)),
      reason: '$scenario $stateLabel manage models label',
    );
    final advanced = find.byKey(
      const ValueKey('settings-asr-local-advanced-toggle'),
    );
    expect(advanced, findsOneWidget, reason: '$scenario $stateLabel local advanced');
    _expectKeyTextNotTruncated(
      tester,
      find.descendant(
        of: advanced,
        matching: find.text(en.settingsAsrAdvancedOptions),
      ),
      reason: '$scenario $stateLabel local advanced label',
    );
    _expectAutoSwitchCopy(
      tester,
      en,
      scenario: scenario,
      stateLabel: '$stateLabel local',
      reason: en.settingsAsrAutoNoLocalModel,
    );
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      download,
      screenSize: size,
      reason: '$scenario $stateLabel download',
    );
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      manage,
      screenSize: size,
      reason: '$scenario $stateLabel manage models',
    );
    _expectNoException(tester, '$scenario $stateLabel local panel');
  }

  Future<void> verifyCloudPanel() async {
    expect(
      find.byKey(const ValueKey('settings-asr-cloud-panel')),
      findsOneWidget,
      reason: '$scenario $stateLabel cloud panel',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-panel')),
      findsNothing,
      reason: '$scenario $stateLabel local hidden in cloud mode',
    );
    final row = find.byKey(
      const ValueKey(
        'settings-asr-profile-${_MatrixController.cloudProfileId}',
      ),
    );
    expect(row, findsOneWidget, reason: '$scenario $stateLabel cloud profile');
    final badge = find.byKey(
      const ValueKey(
        'settings-asr-profile-status-${_MatrixController.cloudProfileId}',
      ),
    );
    expect(
      tester.widget<Text>(badge).data,
      en.settingsAsrStatusVerified,
      reason: '$scenario $stateLabel cloud badge',
    );
    _expectKeyTextNotTruncated(
      tester,
      badge,
      reason: '$scenario $stateLabel cloud badge layout',
    );
    final add = find.byKey(const ValueKey('settings-asr-add'));
    expect(add, findsOneWidget, reason: '$scenario $stateLabel add profile');
    _expectKeyTextNotTruncated(
      tester,
      find.descendant(of: add, matching: find.text(en.settingsAsrAddProfile)),
      reason: '$scenario $stateLabel add profile label',
    );
    _expectAutoSwitchCopy(
      tester,
      en,
      scenario: scenario,
      stateLabel: '$stateLabel cloud',
      reason: en.asrSettingsLoadingConfig,
    );
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      add,
      screenSize: size,
      reason: '$scenario $stateLabel add profile',
    );
    _expectNoException(tester, '$scenario $stateLabel cloud panel');
  }

  if (configured) {
    await verifyCloudPanel();
  } else {
    final offNote = find.byKey(const ValueKey('settings-asr-off-note'));
    expect(offNote, findsOneWidget, reason: '$scenario $stateLabel off note');
    expect(
      tester.widget<Text>(offNote).data,
      en.settingsAsrOffNote,
      reason: '$scenario $stateLabel off note text',
    );
    _expectKeyTextNotTruncated(
      tester,
      offNote,
      reason: '$scenario $stateLabel off note layout',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-panel')),
      findsNothing,
      reason: '$scenario $stateLabel local hidden in off mode',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-cloud-panel')),
      findsNothing,
      reason: '$scenario $stateLabel cloud hidden in off mode',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-auto-switch')),
      findsNothing,
      reason: '$scenario $stateLabel auto hidden in off mode',
    );
  }

  await _verifyAdaptiveSegmented<dynamic>(
    tester,
    scenario: scenario,
    state: '$stateLabel ASR mode',
    screenSize: size,
    labels: <String>[
      en.settingsAsrModeOff,
      en.settingsAsrModeLocal,
      en.settingsAsrModeCloud,
    ],
    initialSelectedLabel: configured
        ? en.settingsAsrModeCloud
        : en.settingsAsrModeOff,
    optionToSelect: en.settingsAsrModeLocal,
    selectedLabelAfter: en.settingsAsrModeLocal,
    controlKeyName: 'settings-asr-mode-choice',
    adaptiveOverride: find.ancestor(
      of: find.byKey(const ValueKey('settings-asr-mode-choice')),
      matching: find.byWidgetPredicate((widget) => widget is AdaptiveSegmented),
    ),
    expectedSegmentedOverride: true,
    verifyAfterSelect: verifyLocalPanel,
  );
  _expectNoException(tester, '$scenario $stateLabel ASR mode done');

  if (configured) {
    await _verifyAdaptiveSegmented<dynamic>(
      tester,
      scenario: scenario,
      state: '$stateLabel ASR mode back to cloud',
      screenSize: size,
      labels: <String>[
        en.settingsAsrModeOff,
        en.settingsAsrModeLocal,
        en.settingsAsrModeCloud,
      ],
      initialSelectedLabel: en.settingsAsrModeLocal,
      optionToSelect: en.settingsAsrModeCloud,
      selectedLabelAfter: en.settingsAsrModeCloud,
      controlKeyName: 'settings-asr-mode-choice',
      adaptiveOverride: find.ancestor(
        of: find.byKey(const ValueKey('settings-asr-mode-choice')),
        matching: find.byWidgetPredicate(
          (widget) => widget is AdaptiveSegmented,
        ),
      ),
      expectedSegmentedOverride: true,
      verifyAfterSelect: verifyCloudPanel,
    );
    _expectNoException(tester, '$scenario $stateLabel ASR cloud restored');

    await _verifyProfileEditorDialog(tester, en, scenario, stateLabel, size);
    _expectNoException(tester, '$scenario $stateLabel editor dialog done');
  }
  _expectNoException(tester, '$scenario $stateLabel done');
}

Future<void> _verifyDetail(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  Size size,
  double scale,
) async {
  const reference = RecordingReference(
    fileId: 101,
    path: '/tmp/101_weekly_review.opus',
  );
  const sourceText = 'Weekly design review notes.';
  const translationText = 'Translated weekly design review notes.';
  const title = 'Weekly design review';
  final c = _MatrixController()
    ..seedView(
      const RecordingViewData(
        reference: reference,
        title: title,
        text: sourceText,
        path: '/tmp/101_weekly_review.opus',
        translation: RecordingTranslation(
          text: translationText,
          sourceLanguage: 'en',
          targetLanguage: 'zh',
          provider: SttProvider.apple,
          sourceRevision: 1,
        ),
        sourceLanguage: 'en',
      ),
    );
  addTearDown(c.dispose);
  await _pump(
    tester,
    const RecordingDetailScreen(reference: reference),
    c,
    size,
    scale,
  );
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario detail initial');

  _expectTooltipBackedEllipsis(
    tester,
    find.descendant(of: find.byType(AppBar), matching: find.text(title)),
    title,
    tooltipScope: find.byType(AppBar),
    reason: '$scenario detail title',
  );
  final share = _tooltipWith(en.detailShareTooltip);
  final more = _tooltipWith(en.detailMoreTooltip);
  final copyOriginal = _tooltipWith(en.detailCopyOriginal);
  final play = _tooltipWith(en.playerPlayTooltip);
  expect(share, findsOneWidget, reason: '$scenario detail share');
  expect(more, findsOneWidget, reason: '$scenario detail more');
  expect(copyOriginal, findsOneWidget, reason: '$scenario detail copy');
  expect(play, findsOneWidget, reason: '$scenario detail play');
  for (final entry in <(String, Finder)>[
    ('share', share),
    ('more', more),
    ('copy', copyOriginal),
    ('play', play),
  ]) {
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      entry.$2,
      screenSize: size,
      reason: '$scenario detail ${entry.$1}',
    );
  }

  final toolbar = find.byKey(const ValueKey('recording-detail-reader-toolbar'));
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    toolbar,
    screenSize: size,
    reason: '$scenario detail reader toolbar',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: find.byKey(const ValueKey('source-reader')),
      matching: find.text(sourceText),
    ),
    reason: '$scenario detail source text',
  );
  // IndexedStack keeps both readers mounted and laid out; the hidden
  // translation reader is already in the tree and becomes the painted one
  // after the toolbar toggles below.
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(
      of: find.byKey(const ValueKey('translation-reader'), skipOffstage: false),
      matching: find.text(translationText, skipOffstage: false),
      skipOffstage: false,
    ),
    reason: '$scenario detail translation text',
  );

  await _verifyAdaptiveSegmented<bool>(
    tester,
    scenario: scenario,
    state: 'detail translation',
    screenSize: size,
    labels: <String>[en.detailOriginalLabel, en.detailTranslationLabel],
    initialSelectedLabel: en.detailOriginalLabel,
    optionToSelect: en.detailTranslationLabel,
    selectedLabelAfter: en.detailTranslationLabel,
    verifyAfterSelect: () async {
      expect(
        _tooltipWith(en.detailCopyTranslation),
        findsOneWidget,
        reason: '$scenario detail copy translation tooltip',
      );
      _expectKeyTextNotTruncated(
        tester,
        find.descendant(
          of: find.byKey(const ValueKey('translation-reader')),
          matching: find.text(translationText),
        ),
        reason: '$scenario detail translation text after toggle',
      );
      await _expectInsideScreenAfterEnsureVisible(
        tester,
        toolbar,
        screenSize: size,
        reason: '$scenario detail reader toolbar after toggle',
      );
    },
  );

  await _expectInsideScreenAfterEnsureVisible(
    tester,
    find.byType(InlinePlayer),
    screenSize: size,
    reason: '$scenario detail player',
  );
  _expectNoException(tester, '$scenario detail done');
}

Future<void> _verifyScan(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  Size size,
  double scale,
) async {
  final first = ScannedDevice(
    id: 'd3200-1',
    name: 'soundcore Work',
    rssi: -72,
    productCode: 'D3200',
    isD3200: true,
  );
  final second = ScannedDevice(
    id: 'd3200-2',
    name: 'soundcore Work',
    rssi: -58,
    productCode: 'D3200',
    isD3200: true,
  );
  final c = _MatrixController()
    ..devices = <ScannedDevice>[first, second]
    ..activeDevice = first
    ..phase = AppPhase.connecting;
  addTearDown(c.dispose);
  await _pump(tester, const Scaffold(body: ScanDevicesSheet()), c, size, scale);
  await tester.pump(const Duration(milliseconds: 400));
  _expectNoException(tester, '$scenario scan initial');

  _expectKeyTextNotTruncated(
    tester,
    find.text(en.libraryScanDevices),
    reason: '$scenario scan sheet title',
  );
  final close = _tooltipWith(en.commonClose);
  expect(close, findsOneWidget, reason: '$scenario scan close');
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    close,
    screenSize: size,
    reason: '$scenario scan close',
  );

  final connectingTexts = find.text(en.menuStateConnecting);
  expect(
    connectingTexts,
    findsNWidgets(2),
    reason: '$scenario scan connecting header and subtitle',
  );
  _expectKeyTextNotTruncated(
    tester,
    connectingTexts.first,
    reason: '$scenario scan connecting header',
  );

  final tiles = find.byType(SurfaceCard);
  expect(tiles, findsNWidgets(2), reason: '$scenario scan device tiles');
  for (var i = 0; i < 2; i++) {
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      tiles.at(i),
      screenSize: size,
      reason: '$scenario scan tile $i',
    );
  }
  expect(
    _tooltipWith('soundcore Work'),
    findsNWidgets(2),
    reason: '$scenario scan device name tooltips',
  );
  for (var i = 0; i < 2; i++) {
    final tile = tiles.at(i);
    final name = find.descendant(
      of: tile,
      matching: find.text('soundcore Work'),
    );
    _expectTooltipWrappedFlexibleText(
      tester,
      name,
      'soundcore Work',
      tooltipScope: tile,
      reason: '$scenario scan tile $i name',
    );
    expect(
      tester.widget<Text>(name).maxLines,
      1,
      reason: '$scenario scan tile $i name maxLines',
    );
  }

  final tile1 = tiles.at(0);
  final tile2 = tiles.at(1);
  final row1Subtitle = find.descendant(
    of: tile1,
    matching: find.text(en.menuStateConnecting),
  );
  _expectTooltipWrappedFlexibleText(
    tester,
    row1Subtitle,
    en.menuStateConnecting,
    tooltipScope: tile1,
    reason: '$scenario scan connecting subtitle',
  );
  expect(
    tester.widget<Text>(row1Subtitle).maxLines,
    1,
    reason: '$scenario scan connecting subtitle maxLines',
  );
  final row2Subtitle = find.descendant(
    of: tile2,
    matching: find.text(second.subtitle),
  );
  _expectTooltipWrappedFlexibleText(
    tester,
    row2Subtitle,
    second.subtitle,
    tooltipScope: tile2,
    reason: '$scenario scan second subtitle',
  );
  expect(
    tester.widget<Text>(row2Subtitle).maxLines,
    1,
    reason: '$scenario scan second subtitle maxLines',
  );

  _expectStatusPillClamped(
    tester,
    find.text(en.scanConnectingPill),
    reason: '$scenario scan connecting pill',
  );
  _expectStatusPillClamped(
    tester,
    find.text('-58 dBm'),
    reason: '$scenario scan rssi pill',
  );

  final rescan = find.widgetWithText(TextButton, en.wavCleanupRescan);
  expect(rescan, findsOneWidget, reason: '$scenario scan rescan');
  _expectKeyTextNotTruncated(
    tester,
    find.descendant(of: rescan, matching: find.text(en.wavCleanupRescan)),
    reason: '$scenario scan rescan label',
  );
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    rescan,
    screenSize: size,
    reason: '$scenario scan rescan',
  );

  c.phase = AppPhase.scanning;
  c.notifyListeners();
  await tester.pump();
  _expectNoException(tester, '$scenario scan scanning');
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.scanFoundDevices),
    reason: '$scenario scan found header',
  );
  _expectKeyTextNotTruncated(
    tester,
    find.text(en.scanScanningMore),
    reason: '$scenario scan scanning subtitle',
  );
  expect(
    find.text(en.scanConnectingPill),
    findsNothing,
    reason: '$scenario scan connecting pill cleared',
  );
  _expectNoException(tester, '$scenario scan done');
}

Future<void> _verifyWifiSheet(
  WidgetTester tester,
  AppLocalizations en,
  String scenario,
  Size size,
  double scale,
) async {
  final c = _MatrixController()..connected = true;
  addTearDown(c.dispose);
  await _pump(tester, _WifiSheetHarness(controller: c), c, size, scale);
  await tester.pump();
  final open = find.byKey(const ValueKey('open-wifi-sheet'));
  expect(open, findsOneWidget, reason: '$scenario wifi open');
  await tester.tap(open);
  await tester.pump();
  await _pumpUntil(
    tester,
    () =>
        find.text(en.wifiSheetStep2Manual).evaluate().isNotEmpty &&
        find.byKey(const ValueKey('wifi-export-primary')).evaluate().isNotEmpty,
    reason: '$scenario wifi manual sheet',
  );
  // Once probing settles there is no indeterminate spinner left; finish the
  // bottom-sheet route transition before measuring rectangles.
  await tester.pumpAndSettle();
  _expectNoException(tester, '$scenario wifi open');

  // The manual-join hotspot state is the one the public flow can hold: a
  // reachable SoftAP immediately starts the export in the same async
  // continuation as the reachability probe, so the auto-start notice Row
  // never coexists with a rendered frame. The always-present auto-detect
  // note below covers the same copy slot.
  final sheet = find.byType(BottomSheet);
  expect(sheet, findsOneWidget, reason: '$scenario wifi sheet');
  Finder inSheet(Finder matching) =>
      find.descendant(of: sheet, matching: matching);

  _expectKeyTextNotTruncated(
    tester,
    inSheet(find.text(en.wifiSheetTitle)),
    reason: '$scenario wifi title',
  );
  _expectKeyTextNotTruncated(
    tester,
    inSheet(find.text(en.wifiSheetStep1Title)),
    reason: '$scenario wifi step 1',
  );
  _expectKeyTextNotTruncated(
    tester,
    inSheet(find.text(en.wifiSheetStep2Manual)),
    reason: '$scenario wifi step 2 manual',
  );
  _expectKeyTextNotTruncated(
    tester,
    inSheet(find.text(en.wifiSheetStep3Title)),
    reason: '$scenario wifi step 3',
  );
  _expectKeyTextNotTruncated(
    tester,
    inSheet(find.text(en.wifiSheetHotspotInfoCard(_MatrixController.wifiSsid))),
    reason: '$scenario wifi hotspot info',
  );
  _expectKeyTextNotTruncated(
    tester,
    inSheet(find.text(en.wifiSheetAutoDetectNote)),
    reason: '$scenario wifi auto detect note',
  );

  for (final (label, value) in <(String, String)>[
    ('SSID', _MatrixController.wifiSsid),
    (en.wifiSheetPasswordLabel, _MatrixController.wifiPassword),
    (en.wifiSheetEndpointLabel, '192.168.4.1:4433'),
  ]) {
    _expectKeyTextNotTruncated(
      tester,
      inSheet(find.text(label)),
      reason: '$scenario wifi credential label $label',
    );
    _expectKeyTextNotTruncated(
      tester,
      inSheet(find.text(value)),
      reason: '$scenario wifi credential value $value',
    );
  }

  final primary = inSheet(find.byKey(const ValueKey('wifi-export-primary')));
  expect(primary, findsOneWidget, reason: '$scenario wifi primary');
  final primaryLabel = find.descendant(
    of: primary,
    matching: find.text(en.wifiSheetJoinedWifiContinue),
  );
  _expectKeyTextNotTruncated(
    tester,
    primaryLabel,
    reason: '$scenario wifi primary label',
  );
  await _expectInsideScreenAfterEnsureVisible(
    tester,
    primary,
    screenSize: size,
    reason: '$scenario wifi primary',
  );

  final cancel = inSheet(
    find.widgetWithText(AccentButton, en.wifiSheetCancelExport),
  );
  final openSettings = inSheet(
    find.widgetWithText(AccentButton, en.wifiSheetOpenWifiSettings),
  );
  final copy = inSheet(
    find.widgetWithText(AccentButton, en.wifiSheetCopyCredentials),
  );
  for (final entry in <(String, Finder, String)>[
    ('cancel', cancel, en.wifiSheetCancelExport),
    ('open settings', openSettings, en.wifiSheetOpenWifiSettings),
    ('copy credentials', copy, en.wifiSheetCopyCredentials),
  ]) {
    expect(entry.$2, findsOneWidget, reason: '$scenario wifi ${entry.$1}');
    _expectKeyTextNotTruncated(
      tester,
      find.descendant(of: entry.$2, matching: find.text(entry.$3)),
      reason: '$scenario wifi ${entry.$1} label',
    );
    await _expectInsideScreenAfterEnsureVisible(
      tester,
      entry.$2,
      screenSize: size,
      reason: '$scenario wifi ${entry.$1}',
    );
  }
  _expectNoException(tester, '$scenario wifi done');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;
  late File bridgeLogFile;

  setUpAll(() async {
    root = await installAppTestRoot('anker_en_layout_matrix_');
    bridgeLogFile = File(p.join(root.root.path, 'soundcore-bridge.log'));
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(root);
  });

  setUp(() {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
    if (bridgeLogFile.existsSync()) bridgeLogFile.deleteSync();
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  final en = lookupAppLocalizations(const Locale('en'));

  const scenarios = <(String, Size, double)>[
    ('320x740@2x', Size(320, 740), 2),
    ('390x844@2x', Size(390, 844), 2),
    ('520x720', Size(520, 720), 1),
    ('720x560', Size(720, 560), 1),
    ('720x560@2x', Size(720, 560), 2),
    ('899x560', Size(899, 560), 1),
    ('899x560@2x', Size(899, 560), 2),
    ('900x560', Size(900, 560), 1),
    ('900x560@2x', Size(900, 560), 2),
    ('1119x560', Size(1119, 560), 1),
    ('1119x560@2x', Size(1119, 560), 2),
    ('1120x560', Size(1120, 560), 1),
    ('1120x560@2x', Size(1120, 560), 2),
  ];

  for (final scenario in scenarios) {
    final (name, size, scale) = scenario;
    testWidgets('English layout matrix is overflow-free at $name', (
      tester,
    ) async {
      await _verifyEmptyLibrary(tester, en, name, size, scale);
      _expectNoException(tester, '$name empty');

      await _verifyLiveRecording(tester, en, name, size, scale);
      _expectNoException(tester, '$name live');

      await _verifySelection(tester, en, name, size, scale);
      _expectNoException(tester, '$name selection');

      await _verifySettings(
        tester,
        en,
        name,
        size,
        scale,
        configured: false,
        bridgeLogFile: bridgeLogFile,
      );
      _expectNoException(tester, '$name settings unconfigured');

      await _verifySettings(
        tester,
        en,
        name,
        size,
        scale,
        configured: true,
        bridgeLogFile: bridgeLogFile,
      );
      _expectNoException(tester, '$name settings configured');

      await _verifyDetail(tester, en, name, size, scale);
      _expectNoException(tester, '$name detail');

      await _verifyScan(tester, en, name, size, scale);
      _expectNoException(tester, '$name scan');

      await _verifyWifiSheet(tester, en, name, size, scale);
      _expectNoException(tester, '$name wifi');
    });
  }
}
