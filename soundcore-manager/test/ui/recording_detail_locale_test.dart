import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/state/transcript_text.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import '../support/localized_app.dart';

class _DetailController extends RecorderController {
  _DetailController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  List<TranscriptSpeaker> speakers = const [];
  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);
  int? downloadingId;
  BleDownloadProgress? downloadProgressValue;
  bool canCancelDownload = false;
  bool canDownloadFlag = false;
  String? exportWavResult;
  Object? exportWavError;
  int exportWavCalls = 0;
  Object? renameSpeakerError;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  Duration? localDurationForPath(String path) => null;

  @override
  List<TranscriptSpeaker> transcriptSpeakersForPath(String path) => speakers;

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  @override
  int? get activeBleDownloadFileId => downloadingId;

  @override
  BleDownloadProgress? get bleDownloadProgress => downloadProgressValue;

  @override
  bool get canCancelBleDownload => canCancelDownload;

  @override
  bool get canDownloadOverBle => canDownloadFlag;

  @override
  Future<String> exportLocalAsWav(String path) async {
    exportWavCalls++;
    final error = exportWavError;
    if (error != null) throw error;
    return exportWavResult ?? path;
  }

  @override
  Future<void> renameTranscriptSpeaker(
    String path,
    String speakerId,
    String value,
  ) async {
    final error = renameSpeakerError;
    if (error != null) throw error;
  }

  @override
  void dispose() {
    transcription.dispose();
    super.dispose();
  }
}

RecordingViewData _view(
  RecordingReference reference, {
  String title = '周会',
  String text = '原文内容',
  String? path = '/tmp/101_周会.opus',
  RecordingTranslation? translation,
  bool live = false,
  bool paused = false,
  bool audioLocked = false,
}) {
  return RecordingViewData(
    reference: reference,
    title: title,
    text: text,
    path: path,
    translation: translation,
    sourceLanguage: translation == null ? null : 'zh',
    live: live,
    paused: paused,
    audioLocked: audioLocked,
  );
}

const _translation = RecordingTranslation(
  text: 'Translated content',
  sourceLanguage: 'zh',
  targetLanguage: 'en',
  provider: SttProvider.apple,
  sourceRevision: 1,
);

Future<void> _pumpDetail(
  WidgetTester tester,
  _DetailController controller,
  RecordingReference reference,
  AppLocale locale, {
  Size size = const Size(390, 844),
  bool settle = true,
}) async {
  await pumpLocalized(
    tester,
    RecordingDetailScreen(reference: reference),
    locale: locale,
    controller: controller,
    size: size,
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

void _mockClipboard(WidgetTester tester, void Function(String?) onCopied) {
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        onCopied((call.arguments as Map)['text'] as String?);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
}

Future<void> _clearSnackBars(WidgetTester tester) async {
  tester
      .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
      .clearSnackBars();
  await tester.pumpAndSettle();
}

Future<void> _tapDialogAction(WidgetTester tester, String label) async {
  await tester.tap(
    find.descendant(of: find.byType(AlertDialog), matching: find.text(label)),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final en = lookupAppLocalizations(const Locale('en'));

  testWidgets('Chinese detail page copies the original transcript', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 101, path: '/tmp/101_周会.opus');
    final c = _DetailController();
    c.views[reference.key] = _view(reference);
    addTearDown(c.dispose);
    String? copied;
    _mockClipboard(tester, (value) => copied = value);

    await _pumpDetail(tester, c, reference, AppLocale.zh);

    expect(find.byTooltip('分享录音'), findsOneWidget);
    expect(find.byTooltip('更多操作'), findsOneWidget);
    expect(find.byTooltip('复制原文'), findsOneWidget);
    await tester.tap(find.byTooltip('复制原文'));
    await tester.pumpAndSettle();
    expect(copied, '原文内容');
    expect(find.text('已复制原文'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Chinese detail page translates, copies, renames, deletes and '
      'exports WAV', (tester) async {
    const reference = RecordingReference(fileId: 101, path: '/tmp/101_周会.opus');
    final c = _DetailController()..exportWavResult = '/tmp/101_out.wav';
    c.views[reference.key] = _view(reference, translation: _translation);
    addTearDown(c.dispose);
    String? copied;
    _mockClipboard(tester, (value) => copied = value);

    await _pumpDetail(tester, c, reference, AppLocale.zh);

    expect(find.text('原文'), findsOneWidget);
    expect(find.text('译文'), findsOneWidget);
    await tester.tap(find.text('译文'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('复制译文'), findsOneWidget);
    await tester.tap(find.byTooltip('复制译文'));
    await tester.pumpAndSettle();
    expect(copied, 'Translated content');
    expect(find.text('已复制译文'), findsOneWidget);
    await _clearSnackBars(tester);

    // More menu copy.
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    for (final item in const ['重命名', '保存录音', '导出为 WAV', '在 Finder 中显示', '删除…']) {
      expect(find.text(item), findsOneWidget, reason: item);
    }

    // Rename dialog copy.
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsOneWidget);
    expect(find.text('录音名称'), findsOneWidget);
    await _tapDialogAction(tester, '取消');

    // Delete confirmation copy.
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除…'));
    await tester.pumpAndSettle();
    expect(find.text('删除这个本地录音？'), findsOneWidget);
    expect(
      find.text(
        '将永久删除这个本地录音，以及对应的文字稿/说话人姓名/翻译；'
        '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。',
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('删除')),
      findsOneWidget,
    );
    await _tapDialogAction(tester, '取消');

    // Export WAV success and failure notices.
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导出为 WAV'));
    await tester.pumpAndSettle();
    expect(c.exportWavCalls, 1);
    expect(find.text('已导出 101_out.wav'), findsOneWidget);
    await _clearSnackBars(tester);

    c.exportWavError = StateError('wav failed');
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导出为 WAV'));
    await tester.pumpAndSettle();
    expect(find.text('无法导出 WAV，请重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Chinese speaker rename validates and reports save failures', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 101, path: '/tmp/101_周会.opus');
    final c = _DetailController()
      ..speakers = const [
        TranscriptSpeaker(id: 'S1', defaultLabel: '说话人 S1', displayLabel: '张三'),
      ]
      ..renameSpeakerError = StateError('save failed');
    c.views[reference.key] = _view(reference);
    addTearDown(c.dispose);

    await _pumpDetail(tester, c, reference, AppLocale.zh);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人姓名'));
    await tester.pumpAndSettle();
    // Bottom sheet header and speaker row.
    expect(find.text('说话人姓名'), findsOneWidget);
    await tester.tap(find.text('张三'));
    await tester.pumpAndSettle();

    expect(find.text('重命名说话人'), findsOneWidget);
    final input = find.byKey(const ValueKey('speaker-name-input'));
    await tester.enterText(input, '：');
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('保存')),
    );
    await tester.pumpAndSettle();
    expect(find.text('请输入说话人姓名'), findsOneWidget);

    await tester.enterText(input, '李四');
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('保存')),
    );
    await tester.pumpAndSettle();
    expect(find.text('无法保存姓名，请重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('English detail page uses the generated English copy', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 101, path: '/tmp/101_周会.opus');
    final c = _DetailController()..exportWavResult = '/tmp/101_out.wav';
    c.views[reference.key] = _view(reference, translation: _translation);
    addTearDown(c.dispose);
    String? copied;
    _mockClipboard(tester, (value) => copied = value);

    await _pumpDetail(tester, c, reference, AppLocale.en);

    expect(find.byTooltip(en.detailShareTooltip), findsOneWidget);
    expect(find.byTooltip(en.detailMoreTooltip), findsOneWidget);
    expect(find.text(en.detailOriginalLabel), findsOneWidget);
    expect(find.text(en.detailTranslationLabel), findsOneWidget);
    expect(find.byTooltip(en.detailCopyOriginal), findsOneWidget);

    await tester.tap(find.byTooltip(en.detailCopyOriginal));
    await tester.pumpAndSettle();
    expect(copied, '原文内容');
    expect(find.text(en.detailCopiedOriginal), findsOneWidget);
    await _clearSnackBars(tester);

    await tester.tap(find.text(en.detailTranslationLabel));
    await tester.pumpAndSettle();
    expect(find.byTooltip(en.detailCopyTranslation), findsOneWidget);
    await tester.tap(find.byTooltip(en.detailCopyTranslation));
    await tester.pumpAndSettle();
    expect(copied, 'Translated content');
    expect(find.text(en.detailCopiedTranslation), findsOneWidget);
    await _clearSnackBars(tester);

    await tester.tap(find.byTooltip(en.detailMoreTooltip));
    await tester.pumpAndSettle();
    for (final item in [
      en.libraryRename,
      en.detailMenuSave,
      en.detailMenuExportWav,
      en.libraryRevealInFinder,
      en.libraryDeleteMenu,
    ]) {
      expect(find.text(item), findsOneWidget, reason: item);
    }

    await tester.tap(find.text(en.libraryRename));
    await tester.pumpAndSettle();
    expect(find.text(en.libraryRenameRecordingTitle), findsOneWidget);
    expect(find.text(en.libraryRecordingNameLabel), findsOneWidget);
    await _tapDialogAction(tester, en.commonCancel);

    await tester.tap(find.byTooltip(en.detailMoreTooltip));
    await tester.pumpAndSettle();
    await tester.tap(find.text(en.libraryDeleteMenu));
    await tester.pumpAndSettle();
    expect(find.text(en.libraryDeleteLocalSingleTitle), findsOneWidget);
    expect(find.text(en.libraryDeleteLocalSingleBody), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text(en.libraryDelete),
      ),
      findsOneWidget,
    );
    await _tapDialogAction(tester, en.commonCancel);

    await tester.tap(find.byTooltip(en.detailMoreTooltip));
    await tester.pumpAndSettle();
    await tester.tap(find.text(en.detailMenuExportWav));
    await tester.pumpAndSettle();
    expect(find.text(en.detailWavExported('101_out.wav')), findsOneWidget);
    await _clearSnackBars(tester);

    c.exportWavError = StateError('wav failed');
    await tester.tap(find.byTooltip(en.detailMoreTooltip));
    await tester.pumpAndSettle();
    await tester.tap(find.text(en.detailMenuExportWav));
    await tester.pumpAndSettle();
    expect(find.text(en.errorExportWavFailed), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('English speaker rename dialog validates in English', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 101, path: '/tmp/101_周会.opus');
    final c = _DetailController()
      ..speakers = const [
        TranscriptSpeaker(id: 'S1', defaultLabel: '说话人 S1', displayLabel: '张三'),
      ];
    c.views[reference.key] = _view(reference);
    addTearDown(c.dispose);

    await _pumpDetail(tester, c, reference, AppLocale.en);

    await tester.tap(find.byTooltip(en.detailMoreTooltip));
    await tester.pumpAndSettle();
    await tester.tap(find.text(en.detailSpeakerNames));
    await tester.pumpAndSettle();
    await tester.tap(find.text('张三'));
    await tester.pumpAndSettle();
    expect(find.text(en.detailRenameSpeakerTitle), findsOneWidget);

    final input = find.byKey(const ValueKey('speaker-name-input'));
    await tester.enterText(input, ' : ');
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text(en.librarySave),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(en.detailSpeakerNameRequired), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Encrypted raw notice is localized in both locales', (
    tester,
  ) async {
    const zhReference = RecordingReference(
      fileId: 101,
      path: '/tmp/101_Raw.opus.bin',
    );
    final zhController = _DetailController();
    zhController.views[zhReference.key] = _view(
      zhReference,
      text: '',
      path: '/tmp/101_Raw.opus.bin',
    );
    addTearDown(zhController.dispose);
    await _pumpDetail(tester, zhController, zhReference, AppLocale.zh);
    expect(find.text('加密未解密，不可播放 · 可在设备端重新下载'), findsOneWidget);
    expect(find.byType(InlinePlayer), findsNothing);
    expect(tester.takeException(), isNull);

    const enReference = RecordingReference(
      fileId: 101,
      path: '/tmp/101_Raw.opus.bin',
    );
    final enController = _DetailController();
    enController.views[enReference.key] = _view(
      enReference,
      text: '',
      path: '/tmp/101_Raw.opus.bin',
    );
    addTearDown(enController.dispose);
    await _pumpDetail(tester, enController, enReference, AppLocale.en);
    expect(find.text(en.detailEncryptedRawNotice), findsOneWidget);
    expect(find.byType(InlinePlayer), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Transcription progress rows are localized in both locales', (
    tester,
  ) async {
    const path = '/tmp/101_周会.opus';
    const reference = RecordingReference(fileId: 101, path: path);

    final zhController = _DetailController();
    zhController.views[reference.key] = _view(reference);
    zhController.transcription.value = const LocalTranscriptionProgress(
      fileId: 101,
      path: path,
      starting: true,
    );
    addTearDown(zhController.dispose);
    // The starting state shows an indeterminate progress bar, so the screen
    // never settles; pump a frame instead of waiting for animations to stop.
    await _pumpDetail(
      tester,
      zhController,
      reference,
      AppLocale.zh,
      settle: false,
    );
    expect(find.text('准备转写…'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    zhController.transcription.value = const LocalTranscriptionProgress(
      fileId: 101,
      path: path,
      fraction: 0.5,
    );
    await tester.pump();
    expect(find.text('转写中 50%'), findsOneWidget);

    zhController.transcription.value = const LocalTranscriptionProgress(
      fileId: 101,
      path: path,
      fraction: 0.5,
      cancelling: true,
    );
    await tester.pump();
    expect(find.text('正在取消转写…'), findsOneWidget);
    expect(find.text('正在取消…'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('local-transcription-cancel')),
          )
          .onPressed,
      isNull,
    );
    expect(tester.takeException(), isNull);

    final enController = _DetailController();
    enController.views[reference.key] = _view(reference);
    enController.transcription.value = const LocalTranscriptionProgress(
      fileId: 101,
      path: path,
      starting: true,
    );
    addTearDown(enController.dispose);
    await _pumpDetail(
      tester,
      enController,
      reference,
      AppLocale.en,
      settle: false,
    );
    expect(find.text(en.libraryPreparingTranscription), findsOneWidget);
    expect(find.text(en.commonCancel), findsOneWidget);

    enController.transcription.value = const LocalTranscriptionProgress(
      fileId: 101,
      path: path,
      fraction: 0.5,
    );
    await tester.pump();
    expect(find.text(en.libraryTranscribingPercent(50)), findsOneWidget);

    enController.transcription.value = const LocalTranscriptionProgress(
      fileId: 101,
      path: path,
      fraction: 0.5,
      cancelling: true,
    );
    await tester.pump();
    expect(find.text(en.libraryCancellingTranscription), findsOneWidget);
    expect(find.text(en.detailCancelling), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Device download actions and progress are localized', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 101);
    final zhController = _DetailController();
    zhController.views[reference.key] = _view(
      reference,
      title: '设备录音',
      text: '',
      path: null,
    );
    zhController.files = [OfflineFileEntry(fileId: 101, sizeBytes: 100)];
    addTearDown(zhController.dispose);

    await _pumpDetail(tester, zhController, reference, AppLocale.zh, size: const Size(390, 900));
    expect(find.text('连接设备'), findsOneWidget);

    zhController
      ..connected = true
      ..downloadingId = 101
      ..downloadProgressValue = const BleDownloadProgress(
        fileId: 101,
        received: 500,
        expected: 0,
      )
      ..canCancelDownload = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text('下载中…'), findsOneWidget);
    expect(
      find.text('已收 ${StorageSummary.formatBytes(500)}（大小未知）'),
      findsOneWidget,
    );
    expect(find.text('取消下载'), findsOneWidget);
    expect(tester.takeException(), isNull);

    final enController = _DetailController();
    enController.views[reference.key] = _view(
      reference,
      title: '设备录音',
      text: '',
      path: null,
    );
    enController
      ..files = [OfflineFileEntry(fileId: 101, sizeBytes: 100)]
      ..connected = true
      ..canDownloadFlag = true;
    addTearDown(enController.dispose);

    await _pumpDetail(tester, enController, reference, AppLocale.en, size: const Size(390, 900));
    expect(find.text(en.menuConnectDevice), findsNothing);
    expect(find.text(en.detailDownloadRecording), findsOneWidget);

    enController
      ..downloadingId = 101
      ..canDownloadFlag = false
      ..canCancelDownload = true
      ..downloadProgressValue = const BleDownloadProgress(
        fileId: 101,
        received: 1024,
        expected: 2048,
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.detailDownloading), findsOneWidget);
    expect(
      find.text(
        en.detailReceivedKnown(
          StorageSummary.formatBytes(1024),
          StorageSummary.formatBytes(2048),
        ),
      ),
      findsOneWidget,
    );
    expect(find.text(en.libraryCancelDownload), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Live transport controls are localized in both locales', (
    tester,
  ) async {
    const path = '/tmp/102_live.opus';
    const reference = RecordingReference(fileId: 102, path: path);

    final zhController = _DetailController()
      ..recording = true
      ..connected = true;
    zhController.views[reference.key] = _view(
      reference,
      title: '实时',
      text: '实时文字',
      path: path,
      live: true,
    );
    addTearDown(zhController.dispose);
    await _pumpDetail(tester, zhController, reference, AppLocale.zh);
    expect(find.text('录音中'), findsWidgets);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('结束'), findsOneWidget);

    // Paused while connected: resume and stop.
    zhController
      ..recording = false
      ..notifyListeners();
    zhController.views[reference.key] = _view(
      reference,
      title: '实时',
      text: '实时文字',
      path: path,
      paused: true,
    );
    await tester.pump();
    expect(find.text('继续'), findsOneWidget);
    expect(find.text('结束'), findsOneWidget);

    // Paused while disconnected: reconnect entry.
    zhController
      ..connected = false
      ..notifyListeners();
    await tester.pump();
    expect(find.text('连接设备'), findsOneWidget);
    expect(tester.takeException(), isNull);

    final enController = _DetailController()
      ..recording = true
      ..connected = true;
    enController.views[reference.key] = _view(
      reference,
      title: 'Live',
      text: 'live text',
      path: path,
      live: true,
    );
    addTearDown(enController.dispose);
    await _pumpDetail(tester, enController, reference, AppLocale.en);
    expect(find.text(en.detailPause), findsOneWidget);
    expect(find.text(en.detailEnd), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Saving take label is localized in both locales', (
    tester,
  ) async {
    const path = '/tmp/103_saving.opus';
    const reference = RecordingReference(fileId: 103, path: path);

    final zhController = _DetailController();
    zhController.views[reference.key] = _view(
      reference,
      title: '保存中',
      text: '',
      path: path,
      audioLocked: true,
    );
    addTearDown(zhController.dispose);
    await _pumpDetail(tester, zhController, reference, AppLocale.zh);
    expect(find.text('正在保存录音'), findsOneWidget);

    final enController = _DetailController();
    enController.views[reference.key] = _view(
      reference,
      title: '保存中',
      text: '',
      path: path,
      audioLocked: true,
    );
    addTearDown(enController.dispose);
    await _pumpDetail(tester, enController, reference, AppLocale.en);
    expect(find.text(en.recordingSavingTake), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Follow-latest button is localized', (tester) async {
    final longText = List.generate(
      100,
      (i) => 'Paragraph $i: a sentence with enough text to read.',
    ).join('\n');
    await pumpLocalized(
      tester,
      Scaffold(
        body: RecordingTextReader(
          key: const ValueKey('reader'),
          text: longText,
          live: true,
        ),
      ),
      locale: AppLocale.en,
      size: const Size(390, 844),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byKey(const ValueKey('reader')), const Offset(0, 360));
    await tester.pumpAndSettle();
    expect(find.text(en.detailFollowLatest), findsOneWidget);
    await tester.tap(find.text(en.detailFollowLatest));
    await tester.pumpAndSettle();
    expect(find.text(en.detailFollowLatest), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
