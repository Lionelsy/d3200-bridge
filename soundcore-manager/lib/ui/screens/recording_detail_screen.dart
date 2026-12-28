import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, ValueListenable, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../l10n/app_l10n.dart';
import '../../platform/asr_local_transcription.dart';
import '../../platform/transcription_engine_service.dart';
import '../../platform/main_window_visibility.dart';
import '../../protocol/models.dart';
import '../../state/device_delete_status.dart';
import '../../state/export_catalog.dart';
import '../../state/recorder_controller.dart';
import '../../state/storage_summary.dart';
import '../../state/transcript_text.dart';
import '../../theme/app_tokens.dart';
import '../recording_presentation.dart';
import '../widgets/adaptive_segmented.dart';
import '../widgets/inline_player.dart';
import '../widgets/live_level_bars.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/transcribe_confirm_dialog.dart';
import '../widgets/window_drag_area.dart';

class RecordingDetailScreen extends StatefulWidget {
  const RecordingDetailScreen({
    super.key,
    required this.reference,
    this.embedded = false,
    this.revealInFinder,
    this.transcriptionEngineHealth,
    this.onUserInteraction,
  });

  final RecordingReference reference;

  /// Wide/medium workbench pane form: no Scaffold/AppBar or back button, a
  /// 66 pt pane header, and the existing body/transport below it.
  final bool embedded;

  /// Optional test seam for the「在 Finder 中显示」menu action.
  ///
  /// Production leaves this null and reveals through `open -R`; widget tests
  /// inject a recorder so they never launch Finder.
  final Future<void> Function(String path)? revealInFinder;

  /// Optional test seam for the local engine health read by the live empty
  /// transcript hint. Production leaves this null and uses the singleton.
  final ValueListenable<TranscriptionEngineHealth>? transcriptionEngineHealth;

  /// Invoked when the user actively interacts with this detail screen (e.g.
  /// opens the overflow menu, copies, scrolls, selects text, or plays audio).
  /// The narrow shell uses this to pin an auto-opened live detail page open.
  final VoidCallback? onUserInteraction;

  @override
  State<RecordingDetailScreen> createState() => _RecordingDetailScreenState();
}

class _RecordingDetailScreenState extends State<RecordingDetailScreen> {
  bool _showTranslation = false;
  bool _showTimestamps = true;

  /// In-flight guards for the asynchronous toolbar actions. Each operation
  /// opens a picker or a share sheet, so a second tap must not start another
  /// round trip (or a second conversion of the same file) while the first one
  /// is unresolved. They gate the handlers only; the buttons keep their
  /// regular enabled look.
  bool _sharing = false;
  bool _saving = false;
  bool _exportingWav = false;
  bool _deleting = false;
  bool _hasSourceSelection = false;
  bool _hasTranslationSelection = false;

  void _markInteracted() {
    widget.onUserInteraction?.call();
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _downloadAndTranscribe(OfflineFileEntry file) async {
    _markInteracted();
    final l = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final outcome = await context
        .read<RecorderController>()
        .downloadAndTranscribeDeviceFile(file);
    final text = outcome.message.isNotEmpty
        ? outcome.message
        : l.detailTranscribeCancelled;
    final activeMessenger =
        (mounted ? ScaffoldMessenger.maybeOf(context) : null) ?? messenger;
    if (activeMessenger == null || !activeMessenger.mounted) return;
    activeMessenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _share(RecordingViewData recording) async {
    _markInteracted();
    if (_sharing) return;
    final l = context.l10n;
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    _sharing = true;
    try {
      final paths = await context
          .read<RecorderController>()
          .prepareLocalSharePaths([path]);
      if (paths.isEmpty) throw StateError('recording_file_missing');
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: recording.title,
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } on LocalSharePreparationException catch (error) {
      _notice(l.libraryShareFailedCount(error.failed.length));
    } catch (error) {
      _notice(l.detailShareFailed);
    } finally {
      _sharing = false;
    }
  }

  Future<void> _save(RecordingViewData recording) async {
    _markInteracted();
    if (_saving) return;
    final l = context.l10n;
    if (recording.audioLocked || recording.path == null) return;
    if (Platform.isIOS) return _share(recording);
    _saving = true;
    try {
      final destination = await getDirectoryPath(
        confirmButtonText: l.librarySave,
        canCreateDirectories: true,
      );
      if (destination == null || !mounted) return;
      final result = await context.read<RecorderController>().saveLocalCopies([
        recording.path!,
      ], destination);
      _notice(
        result.failed.isEmpty
            ? result.transcripts > 0
                  ? l.detailSavedRecordingWithTranscript
                  : l.detailSavedRecording
            : l.detailSaveFailed,
      );
    } catch (error) {
      _notice(l.detailSaveError);
    } finally {
      _saving = false;
    }
  }

  Future<void> _rename(RecordingViewData recording) async {
    _markInteracted();
    final l = context.l10n;
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    final label = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(
        title: l.libraryRenameRecordingTitle,
        label: l.libraryRecordingNameLabel,
        initialName: ExportCatalog.editableLabelFromPath(path),
        maxLength: 100,
        validate: (value) {
          ExportCatalog.renamedFileName(path, value, l10n: l);
          return value.trim();
        },
      ),
    );
    if (label == null || !mounted) return;
    try {
      await context.read<RecorderController>().renameLocalExport(path, label);
    } on StateError catch (error) {
      // The controller's own reason (missing file, duplicate name, …) is the
      // actionable part; a generic sentence would hide it.
      _notice(l.detailRenameFailedWithReason(error.message));
    } catch (error) {
      _notice(l.libraryRenameFailedGeneric);
    }
  }

  Future<void> _exportWav(RecordingViewData recording) async {
    _markInteracted();
    if (_exportingWav) return;
    final l = context.l10n;
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    _exportingWav = true;
    try {
      final controller = context.read<RecorderController>();
      final produced = await controller.exportLocalAsWav(path);
      if (!mounted) return;
      _notice(l.detailWavExported(produced.split('/').last));
    } catch (error) {
      if (!mounted) return;
      _notice(l.errorExportWavFailed);
    } finally {
      _exportingWav = false;
    }
  }

  Future<void> _transcribe(RecordingViewData recording) async {
    _markInteracted();
    final l = context.l10n;
    final path = recording.path;
    if (path == null) return;
    final startedKey = widget.reference.key;
    if (recording.text.trim().isNotEmpty) {
      final confirmed = await confirmLocalTranscribe(context);
      if (!confirmed || !mounted || widget.reference.key != startedKey) return;
    }
    // The controller never throws here: every failure is an outcome with a
    // user-facing message, so no try/catch is needed.
    final outcome = await context
        .read<RecorderController>()
        .transcribeLocalExport(path);
    if (!mounted || widget.reference.key != startedKey) return;
    _notice(
      outcome.status == LocalTranscriptionStatus.cancelled
          ? l.detailTranscribeCancelled
          : outcome.message,
    );
  }

  static Future<void> _revealInFinder(String path) async {
    if (!Platform.isMacOS) return;
    try {
      await Process.run('open', ['-R', path]);
    } on ProcessException {
      // The file can disappear between opening the menu and acting on it;
      // there is nothing useful to show for a failed Finder reveal.
    }
  }

  Future<void> _reveal(RecordingViewData recording) async {
    _markInteracted();
    final path = recording.path;
    if (path == null) return;
    await (widget.revealInFinder ?? _revealInFinder)(path);
  }

  Future<void> _delete(RecordingViewData recording) async {
    _markInteracted();
    if (_deleting) return;
    final l = context.l10n;
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    _deleting = true;
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) {
          final dialogL = dialogContext.l10n;
          return AlertDialog(
            scrollable: true,
            title: Text(dialogL.libraryDeleteLocalSingleTitle),
            content: Text(dialogL.libraryDeleteLocalSingleBody),
            actions: [
              TextButton(
                key: const ValueKey('recording-detail-delete-cancel'),
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(dialogL.commonCancel),
              ),
              TextButton(
                key: const ValueKey('recording-detail-delete-confirm'),
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(
                  dialogL.libraryDelete,
                  style: TextStyle(color: context.appColors.coral),
                ),
              ),
            ],
          );
        },
      );
      if (confirmed != true || !mounted) return;
      final controller = context.read<RecorderController>();
      final messenger = ScaffoldMessenger.of(context);
      final navigator = Navigator.of(context);
      final result = await controller.deleteLocalExports([path]);
      final failed =
          result.failed.isNotEmpty || controller.exportedPaths.contains(path);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            failed ? l.libraryDeleteFailed : l.detailDeletedOne,
          ),
        ),
      );
      if (!failed &&
          !widget.embedded &&
          mounted &&
          navigator.canPop()) {
        navigator.pop();
      }
    } finally {
      _deleting = false;
    }
  }

  Future<void> _speakers(RecordingViewData recording) async {
    _markInteracted();
    final l = context.l10n;
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    final controller = context.read<RecorderController>();
    final speaker = await showModalBottomSheet<TranscriptSpeaker>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * .65,
          ),
          child: ListView(
            shrinkWrap: true,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Text(
                  context.l10n.detailSpeakerNames,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              for (final speaker in controller.transcriptSpeakersForPath(path))
                ListTile(
                  title: Text(speaker.displayLabel),
                  trailing: const Icon(Icons.edit_outlined),
                  onTap: () => Navigator.pop(context, speaker),
                ),
            ],
          ),
        ),
      ),
    );
    if (speaker == null || !mounted) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(
        title: l.detailRenameSpeakerTitle,
        label: l.detailSpeakerNames,
        initialName: speaker.displayLabel,
        maxLength: 40,
        inputKey: const ValueKey('speaker-name-input'),
        validate: (value) {
          final name = value
              .trim()
              .replaceFirst(RegExp('[:\uFF1A]\\s*\$'), '')
              .trimRight();
          if (name.isEmpty) throw ArgumentError(l.detailSpeakerNameRequired);
          return name;
        },
      ),
    );
    if (name == null || !mounted) return;
    try {
      await controller.renameTranscriptSpeaker(path, speaker.id, name);
    } catch (error) {
      _notice(l.detailSpeakerSaveFailed);
    }
  }

  @override
  void didUpdateWidget(RecordingDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reference.key != widget.reference.key) {
      _showTranslation = false;
      _showTimestamps = true;
      _hasSourceSelection = false;
      _hasTranslationSelection = false;
    }
  }

  void _setReaderSelection(bool translation, bool hasSelection) {
    if (hasSelection) _markInteracted();
    if (translation) {
      _hasTranslationSelection = hasSelection;
    } else {
      _hasSourceSelection = hasSelection;
    }
  }

  Widget _shareButton(
    RecordingViewData recording,
    bool fileReady, {
    bool compact = false,
  }) {
    final l = context.l10n;
    return IconButton(
      tooltip: l.detailShareTooltip,
      onPressed: fileReady ? () => _share(recording) : null,
      iconSize: compact ? 18 : null,
      // 28 pt visual (spec §4.6) backed by the theme's padded tap target:
      // `padded` keeps the rendered hit area at 48 pt without growing the ink.
      style: compact
          ? IconButton.styleFrom(
              minimumSize: const Size.square(28),
              maximumSize: const Size.square(28),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.padded,
            )
          : null,
      icon: const Icon(Icons.ios_share_rounded),
    );
  }

  Widget _moreButton(
    RecordingViewData recording,
    bool fileReady,
    bool hasSpeakers, {
    bool compact = false,
  }) {
    final c = context.watch<RecorderController>();
    final asrConfigured = c.asrConfigured;
    final encrypted =
        recording.path != null &&
        ExportCatalog.isEncryptedRawPath(recording.path!);
    final hasTranscript = recording.text.trim().isNotEmpty;
    final canTranscribe =
        fileReady && !encrypted && !c.batchTranscriptionActive;
    final path = recording.path;
    final transcribingHere =
        path != null && c.localTranscriptionFor(path) != null;
    final mutationBusy =
        c.phase == AppPhase.busy ||
        c.isExporting ||
        c.isWifiExportSession ||
        c.autoTransferActive ||
        c.activeBleDownloadFileId != null ||
        c.batchTranscriptionActive;
    final deleteReady =
        recordingTakeState(
              recording,
              unknown: c.deviceTakeMayBeOpenFor(recording.reference),
            ) ==
            RecordingTakeState.none &&
        fileReady &&
        !transcribingHere &&
        !mutationBusy;
    final revealEnabled = path != null;
    final l = context.l10n;
    return PopupMenuButton<String>(
      tooltip: l.detailMoreTooltip,
      onOpened: _markInteracted,
      iconSize: compact ? 18 : null,
      padding: compact ? EdgeInsets.zero : const EdgeInsets.all(8),
      // `constraints` on PopupMenuButton sizes the *menu* (showMenu), not the
      // button, so the compact size must go through the IconButton style.
      style: compact
          ? IconButton.styleFrom(
              minimumSize: const Size.square(28),
              maximumSize: const Size.square(28),
              padding: EdgeInsets.zero,
              // Match the share action: 28 pt ink, 48 pt hit target.
              tapTargetSize: MaterialTapTargetSize.padded,
            )
          : null,
      onSelected: (action) {
        switch (action) {
          case 'rename':
            _rename(recording);
          case 'save':
            _save(recording);
          case 'wav':
            _exportWav(recording);
          case 'transcribe':
            _transcribe(recording);
          case 'speakers':
            _speakers(recording);
          case 'reveal':
            _reveal(recording);
          case 'delete':
            _delete(recording);
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'rename',
          enabled: fileReady,
          child: Text(l.libraryRename),
        ),
        PopupMenuItem(
          value: 'save',
          enabled: fileReady,
          child: Text(l.detailMenuSave),
        ),
        PopupMenuItem(
          value: 'wav',
          enabled:
              fileReady &&
              recording.path != null &&
              recording.path!.endsWith('.opus'),
          child: Text(l.detailMenuExportWav),
        ),
        // Owner decision: with no ASR base URL configured the entry is not
        // rendered at all (not rendered-disabled), so the R1b menu-count
        // contracts keep their original numbers.
        if (asrConfigured)
          PopupMenuItem(
            value: 'transcribe',
            enabled: canTranscribe,
            child: Text(
              hasTranscript ? l.libraryRetranscribe : l.libraryTranscribe,
            ),
          ),
        if (hasSpeakers)
          PopupMenuItem(
            value: 'speakers',
            enabled: fileReady,
            child: Text(l.detailSpeakerNames),
          ),
        if (Platform.isMacOS)
          PopupMenuItem(
            value: 'reveal',
            enabled: revealEnabled,
            child: Text(l.libraryRevealInFinder),
          ),
        PopupMenuItem(
          value: 'delete',
          enabled: deleteReady && !_deleting,
          child: Text(l.libraryDeleteMenu),
        ),
      ],
    );
  }

  String _detailMeta(
    RecordingViewData recording,
    RecordingTakeState state, {
    Duration? duration,
  }) {
    final base = () {
      final id = recording.reference.fileId;
      if (id != null) {
        final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
        String two(int value) => value.toString().padLeft(2, '0');
        final dateText =
            '${date.year}-${two(date.month)}-${two(date.day)}'
            ' · ${two(date.hour)}:${two(date.minute)}';
        // An unrenamed recording's title is already the date/time; repeating
        // it in the meta line would show the same timestamp twice.
        final path = recording.path;
        final hasEditableLabel =
            path != null &&
            ExportCatalog.editableLabelFromPath(path).isNotEmpty;
        return hasEditableLabel ? '$dateText · D3200' : 'D3200';
      }
      final label = recordingTakeLabel(state);
      return label.isEmpty ? 'soundcore Work' : '$label · soundcore Work';
    }();
    if (duration == null) return base;
    return '$base · ${formatRecordedDuration(duration)}';
  }

  Widget _embeddedHeader(
    RecordingViewData recording,
    RecordingTakeState state,
    bool fileReady,
    bool hasSpeakers, {
    Duration? duration,
  }) {
    // 66 pt at 1.0 (12 top + 48 hit target + 6 bottom), but the title/meta
    // stack must grow with large text scales instead of overflowing a fixed
    // height (spec 9.3: minHeight, never height).
    return WindowDragArea(
      key: const ValueKey('window-drag-detail-header'),
      child: Container(
        key: const ValueKey('recording-detail-pane-header'),
        constraints: const BoxConstraints(minHeight: 52),
        foregroundDecoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: context.appColors.border),
          ),
        ),
        child: _detailColumn(
          padding: const EdgeInsets.fromLTRB(
            20,
            AppSpacing.md,
            20,
            AppLayout.detailHeaderBottomGap,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: recording.title,
                      child: Text(
                        recording.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.pageTitle.copyWith(color: context.appColors.textPrimary),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      _detailMeta(recording, state, duration: duration),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.meta.copyWith(color: context.appColors.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              _shareButton(recording, fileReady, compact: true),
              _moreButton(recording, fileReady, hasSpeakers, compact: true),
            ],
          ),
        ),
      ),
    );
  }

  /// Live hero (visual spec §6.5): 88 pt dark teal band with the take
  /// identity, the local 1 Hz elapsed clock, one control set, and five 3×12
  /// level bars driven by the real `RecorderController.liveInputLevel` narrow
  /// signal at 10 Hz (100 ms windows of the device's pre-DSP input).
  Widget _embeddedLiveHero(RecordingViewData recording) {
    return WindowDragArea(
      key: const ValueKey('window-drag-detail-live-hero'),
      child: _EmbeddedLiveHero(recording: recording),
    );
  }

  /// Jump playback to a segment's start. Loads (and starts) the recording
  /// first when it is not the loaded track, and resumes a loaded paused track.
  Future<void> _jumpToSegment(
    RecordingViewData recording,
    TranscriptSegment segment,
  ) async {
    _markInteracted();
    final path = recording.path;
    if (path == null) return;
    final controller = context.read<RecorderController>();
    final sameTrack =
        controller.playingPath == path ||
        (recording.reference.fileId != null &&
            controller.playingFileId == recording.reference.fileId);
    final target = Duration(milliseconds: segment.startMs);
    if (!sameTrack) {
      await controller.playExported(path, fileId: recording.reference.fileId);
      if (!mounted) return;
      final current = context.read<RecorderController>();
      if (current.playingPath != path) return;
      await current.seekTo(target);
      return;
    }
    if (!controller.isPlaying) {
      await controller.playExported(path, fileId: recording.reference.fileId);
      if (!mounted) return;
    }
    await context.read<RecorderController>().seekTo(target);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final c = context.watch<RecorderController>();
    final recording = c.recordingView(widget.reference);
    final translated = recording.translation?.text ?? '';
    final hasTranslation = translated.isNotEmpty;
    // `recording.text` already went through normalizeSttText +
    // applyTranscriptSpeakerAliases in transcriptForPath/FileId. Running the
    // whole-string normalizer again here costs O(text) on every rebuild.
    final source = recording.text;
    final sourceSegments = recording.segments ?? const <TranscriptSegment>[];
    final hasSegments = sourceSegments.isNotEmpty;
    final text = _showTranslation && hasTranslation ? translated : source;
    // One derived state drives the header, the empty hint, the device download
    // and the bottom controls, so they cannot disagree about the same take.
    final unknown = c.deviceTakeMayBeOpenFor(recording.reference);
    final takeState = recordingTakeState(recording, unknown: unknown);
    // Read-only decision snapshot. Hidden while a take owns the recording
    // (live/paused/unknown/finalizing): the delete decision only exists after
    // the take finished, and showing it next to an active take would read as a
    // promise about the still-open file.
    final deviceDeleteStatus = takeState == RecordingTakeState.none
        ? c.deviceDeleteStatusForFileId(recording.reference.fileId)
        : null;
    final deviceDownloadVisible = showsDeviceDownload(
      recording,
      unknown: unknown,
    );
    final fileReady = recording.path != null && !recording.audioLocked;
    // `.opus.bin` is still device ciphertext. It keeps its delete/share
    // entries (sharing fails explicitly in OggOpus), but it must not build an
    // InlinePlayer over bytes that are not Opus frames.
    final encryptedRaw =
        recording.path != null &&
        ExportCatalog.isEncryptedRawPath(recording.path!);
    final hasReaderHeader =
        (source.isEmpty && translated.isEmpty) || deviceDownloadVisible;
    final hasSpeakers =
        recording.path != null &&
        c.transcriptSpeakersForPath(recording.path!).isNotEmpty;
    // Header duration mirrors the inline transport's priority: a loaded
    // player's duration wins over the cached file probe, and active takes
    // (live/paused/unknown/finalizing) never append a local duration.
    final headerDuration =
        takeState == RecordingTakeState.none && recording.path != null
        ? (c.playingPath == recording.path
              ? c.duration
              : c.localDurationForPath(recording.path!))
        : null;

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Narrow (non-embedded) details have no pane header, so the AppBar
        // title carries no date/source; this line restores that meta. The
        // embedded pane header already renders the same string.
        if (!widget.embedded)
          _detailColumn(
            padding: const EdgeInsets.fromLTRB(20, AppSpacing.md, 20, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _detailMeta(recording, takeState, duration: headerDuration),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.meta.copyWith(color: context.appColors.textMuted),
              ),
            ),
          ),
        Align(
          alignment: Alignment.center,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Padding(
              key: const ValueKey('recording-detail-reader-toolbar'),
              padding: const EdgeInsets.symmetric(
                horizontal: 20,
                vertical: AppSpacing.sm,
              ),
              child: Row(
                children: [
                  if (hasTranslation)
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: AdaptiveSegmented<bool>(
                          segments: [
                            ButtonSegment(
                              value: false,
                              label: Text(l.detailOriginalLabel),
                            ),
                            ButtonSegment(
                              value: true,
                              label: Text(l.detailTranslationLabel),
                            ),
                          ],
                          selected: {_showTranslation},
                          showSelectedIcon: false,
                          onSelectionChanged: (value) {
                            _markInteracted();
                            setState(() => _showTranslation = value.first);
                          },
                        ),
                      ),
                    )
                  else
                    Expanded(
                      child: Text(
                        recordingDetailHeaderLabel(takeState, l10n: l),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.appColors.textSecondary),
                      ),
                    ),
                  if (!_showTranslation && hasSegments) ...[
                    IconButton(
                      key: const ValueKey('detail-timestamp-toggle'),
                      tooltip: _showTimestamps
                          ? l.detailHideTimestamps
                          : l.detailShowTimestamps,
                      onPressed: () {
                        _markInteracted();
                        setState(() => _showTimestamps = !_showTimestamps);
                      },
                      icon: Icon(
                        _showTimestamps
                            ? Icons.schedule_rounded
                            : Icons.schedule_outlined,
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('detail-copy-timestamped'),
                      tooltip: l.detailCopyTimestamped,
                      onPressed: () async {
                        _markInteracted();
                        final payload = formatSegmentsWithTimestamps(
                          sourceSegments,
                        );
                        if (payload.isEmpty) return;
                        await Clipboard.setData(
                          ClipboardData(text: payload),
                        );
                        _notice(l.detailCopiedTimestamped);
                      },
                      icon: const Icon(Icons.copy_all_outlined),
                    ),
                  ],
                  if (!_showTranslation &&
                      text.isNotEmpty &&
                      takeState == RecordingTakeState.none &&
                      fileReady &&
                      !encryptedRaw &&
                      c.asrConfigured)
                    ValueListenableBuilder<LocalTranscriptionProgress?>(
                      valueListenable: c.localTranscription,
                      builder: (context, job, _) {
                        final path = recording.path;
                        final transcribingHere =
                            path != null &&
                            c.localTranscriptionFor(path) != null;
                        if (transcribingHere) return const SizedBox.shrink();
                        final busy = job != null || c.batchTranscriptionActive;
                        return IconButton(
                          key: const ValueKey('detail-toolbar-retranscribe'),
                          tooltip: l.libraryRetranscribe,
                          onPressed: busy
                              ? null
                              : () => _transcribe(recording),
                          icon: const Icon(Icons.refresh_rounded),
                        );
                      },
                    ),
                  IconButton(
                    tooltip: _showTranslation && hasTranslation
                        ? l.detailCopyTranslation
                        : l.detailCopyOriginal,
                    onPressed: text.isEmpty
                        ? null
                        : () async {
                            _markInteracted();
                            final String payload;
                            if (_showTranslation && hasTranslation) {
                              payload = translated;
                            } else if (hasSegments) {
                              final joined = joinSegmentsToPlainText(
                                sourceSegments,
                              );
                              final draft =
                                  recording.liveDraftText?.trim() ?? '';
                              payload = draft.isEmpty
                                  ? joined
                                  : '$joined$draft';
                            } else {
                              payload = source;
                            }
                            if (payload.isEmpty) return;
                            await Clipboard.setData(
                              ClipboardData(text: payload),
                            );
                            _notice(
                              _showTranslation && hasTranslation
                                  ? l.detailCopiedTranslation
                                  : l.detailCopiedOriginal,
                            );
                          },
                    icon: const Icon(Icons.copy_outlined),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (deviceDeleteStatus != null)
          _DeviceDeleteStatusLine(status: deviceDeleteStatus),
        if (recording.partial)
          _detailColumn(
            key: const ValueKey('transcript-partial-notice'),
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.info_outline,
                    size: 14,
                    color: context.appColors.warning,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    l.detailTranscriptPartialNotice,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.meta.copyWith(
                      color: context.appColors.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (recording.liveTranscriptionIssueKey != null)
          _detailColumn(
            key: const ValueKey('live-transcription-issue'),
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.info_outline,
                    size: 14,
                    color: context.appColors.warning,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    l.detailLiveTranscriptionIssueHint,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.meta.copyWith(
                      color: context.appColors.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ValueListenableBuilder<LocalTranscriptionProgress?>(
          valueListenable: c.localTranscription,
          builder: (context, _, _) {
            final job = c.localTranscriptionFor(recording.path ?? '');
            // No job for this file: zero height, no visible row at all.
            if (job == null) return const SizedBox.shrink();
            return _LocalTranscriptionStatus(job: job);
          },
        ),
        Expanded(
          child: IndexedStack(
            index: _showTranslation && hasTranslation ? 1 : 0,
            children: [
              for (final translation in [false, true])
                RecordingTextReader(
                  key: ValueKey(
                    translation ? 'translation-reader' : 'source-reader',
                  ),
                  text: translation ? translated : source,
                  live: recording.live,
                  segments: translation ? null : sourceSegments,
                  liveDraftText: translation ? null : recording.liveDraftText,
                  showTimestamps: _showTimestamps,
                  playbackPosition:
                      !translation &&
                          ((recording.path != null &&
                                  c.playingPath == recording.path) ||
                              (recording.reference.fileId != null &&
                                  c.playingFileId ==
                                      recording.reference.fileId))
                      ? c.playbackPosition
                      : null,
                  onSegmentTap:
                      translation ||
                          !fileReady ||
                          takeState != RecordingTakeState.none ||
                          encryptedRaw
                      ? null
                      : (segment) => _jumpToSegment(recording, segment),
                  visible: translation == (_showTranslation && hasTranslation),
                  onSelectionChanged: (hasSelection) =>
                      _setReaderSelection(translation, hasSelection),
                  onUserScroll: _markInteracted,
                  header: !hasReaderHeader || (translation && !hasTranslation)
                      ? null
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (source.isEmpty && translated.isEmpty)
                              ValueListenableBuilder<TranscriptionEngineHealth>(
                                valueListenable:
                                    widget.transcriptionEngineHealth ??
                                    TranscriptionEngineService.instance.health,
                                builder: (context, engineHealth, _) =>
                                    ValueListenableBuilder<
                                      LocalTranscriptionProgress?
                                    >(
                                      valueListenable: c.localTranscription,
                                      builder: (context, job, _) {
                                        final path = recording.path;
                                        final transcribingHere =
                                            path != null &&
                                            c.localTranscriptionFor(path) !=
                                                null;
                                        final showTranscribe =
                                            takeState ==
                                                RecordingTakeState.none &&
                                            fileReady &&
                                            !encryptedRaw &&
                                            !deviceDownloadVisible &&
                                            c.asrConfigured &&
                                            !transcribingHere;
                                        final busy =
                                            job != null ||
                                            c.batchTranscriptionActive;
                                        return _EmptyRecording(
                                          key: const ValueKey(
                                            'empty-recording',
                                          ),
                                          recording: recording,
                                          unknown: unknown,
                                          hasDeviceDownload:
                                              deviceDownloadVisible,
                                          asrEnabled: c.asrEnabled,
                                          localAsrEngine:
                                              c.activeAsrIsLocalEngine,
                                          localEngineStarting:
                                              engineHealth.state ==
                                              TranscriptionEngineState.starting,
                                          showTranscribeAction: showTranscribe,
                                          onTranscribe: busy
                                              ? null
                                              : () => _transcribe(recording),
                                          offlineModelLabel: showTranscribe
                                              ? c.activeOfflineAsrLabel
                                              : null,
                                        );
                                      },
                                    ),
                              ),
                            if (deviceDownloadVisible)
                              _DeviceDownload(
                                recording: recording,
                                onDownloadAndTranscribe: _downloadAndTranscribe,
                              ),
                          ],
                        ),
                ),
            ],
          ),
        ),
      ],
    );
    final Widget? transport =
        takeState != RecordingTakeState.none || recording.audioLocked
        ? _LiveControls(takeState: takeState)
        : encryptedRaw
        ? const _EncryptedRawNotice()
        : fileReady
        ? Container(
            // 1 px separator (§5.4): the opaque Material below must not paint
            // over it, so the border lives on the outer Container and the
            // Material is inset by the border's top edge.
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: context.appColors.border)),
            ),
            child: Material(
              color: context.appColors.bgCard,
              child: SafeArea(
                top: false,
                child: _detailColumn(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 14),
                  child: Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (_) => _markInteracted(),
                    child: InlinePlayer(
                      path: recording.path!,
                      fileId: recording.reference.fileId,
                    ),
                  ),
                ),
              ),
            ),
          )
        : null;

    if (widget.embedded) {
      // §6.5: the wide/medium live take owns the 88 pt hero and its single
      // control set; paused/unknown/finalizing keep the pane header + bottom
      // controls so their established copy/keys stay intact.
      final liveHero = takeState == RecordingTakeState.live;
      // The embedded pane is not a route of its own: the shell's launch focus
      // anchor owns initial focus and breakpoint resets, and this Focus only
      // intercepts Space/←/→ once focus is already inside the detail scope.
      return Focus(
        skipTraversal: true,
        onKeyEvent: _handleDetailKey,
        child: Container(
          key: ValueKey('recording-detail-${widget.reference.key}'),
          color: context.appColors.bg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (liveHero)
                _embeddedLiveHero(recording)
              else
                _embeddedHeader(
                  recording,
                  takeState,
                  fileReady,
                  hasSpeakers,
                  duration: headerDuration,
                ),
              Expanded(child: content),
              if (!liveHero && transport != null) transport,
            ],
          ),
        ),
      );
    }

    // §4.6 narrow header: the title, meta and actions share the transcript
    // column edge. The inset is the exact x of `_detailColumn` below.
    final windowWidth = MediaQuery.sizeOf(context).width;
    final inset = _detailContentInset(windowWidth);
    final canPop = ModalRoute.of(context)?.canPop ?? false;
    final needsNarrowTitlebarClearance =
        defaultTargetPlatform == TargetPlatform.macOS &&
        windowWidth < AppBreakpoints.medium;
    final rawAppBar = AppBar(
      // The implicit leading would keep its own 56 pt slot; both branches
      // below own the slot so the title lands on the content edge.
      automaticallyImplyLeading: false,
      // Narrow panes can fit a 48 pt back affordance inside the content
      // inset; below that the slot falls back to the 56 pt default and the
      // title stops tracking the column (the body still starts at 20).
      leadingWidth: canPop ? math.max(56.0, inset) : 0,
      leading: canPop ? _detailBackButton(inset) : null,
      titleSpacing: canPop ? 0 : inset,
      title: Tooltip(
        message: recording.title,
        child: Text(
          recording.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      actionsPadding: EdgeInsets.only(right: inset),
      flexibleSpace: const WindowDragArea(
        key: ValueKey('window-drag-detail-appbar'),
        child: SizedBox.expand(),
      ),
      actions: [
        _shareButton(recording, fileReady),
        _moreButton(recording, fileReady, hasSpeakers),
      ],
    );
    final PreferredSizeWidget appBar = needsNarrowTitlebarClearance
        ? PreferredSize(
            preferredSize: Size.fromHeight(
              rawAppBar.preferredSize.height + AppLayout.narrowAppBarClearance,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const WindowDragArea(
                  child: SizedBox(height: AppLayout.narrowAppBarClearance),
                ),
                Expanded(child: rawAppBar),
              ],
            ),
          )
        : rawAppBar;
    return Focus(
      autofocus: true,
      skipTraversal: true,
      onKeyEvent: _handleDetailKey,
      child: Scaffold(
        key: ValueKey('recording-detail-${widget.reference.key}'),
        backgroundColor: context.appColors.bg,
        appBar: appBar,
        body: content,
        bottomNavigationBar: transport,
      ),
    );
  }

  bool _focusInEditable() {
    final focusContext = FocusManager.instance.primaryFocus?.context;
    if (focusContext == null) return false;
    var found = focusContext.widget is EditableText;
    if (found) return true;
    focusContext.visitAncestorElements((element) {
      if (element.widget is EditableText) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  bool _focusInControl() {
    final focusContext = FocusManager.instance.primaryFocus?.context;
    if (focusContext == null) return false;
    bool matches(Widget widget) =>
        widget is ButtonStyleButton ||
        widget is InkResponse ||
        widget is PopupMenuButton ||
        widget is Slider;
    if (matches(focusContext.widget)) return true;
    var found = false;
    focusContext.visitAncestorElements((element) {
      if (matches(element.widget)) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  KeyEventResult _handleDetailKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isMetaPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final isSpace = key == LogicalKeyboardKey.space;
    final isLeft = key == LogicalKeyboardKey.arrowLeft;
    final isRight = key == LogicalKeyboardKey.arrowRight;
    if (!isSpace && !isLeft && !isRight) return KeyEventResult.ignored;
    if (isSpace && event is! KeyDownEvent) return KeyEventResult.ignored;
    if (_focusInEditable() || _focusInControl()) {
      return KeyEventResult.ignored;
    }
    final c = context.read<RecorderController>();
    final recording = c.recordingView(widget.reference);
    final hasTranslation = (recording.translation?.text ?? '').isNotEmpty;
    final selectionActive = _showTranslation && hasTranslation
        ? _hasTranslationSelection
        : _hasSourceSelection;
    if (selectionActive) return KeyEventResult.ignored;
    final takeState = recordingTakeState(
      recording,
      unknown: c.deviceTakeMayBeOpenFor(recording.reference),
    );
    final path = recording.path;
    if (takeState != RecordingTakeState.none ||
        path == null ||
        recording.audioLocked ||
        ExportCatalog.isEncryptedRawPath(path)) {
      return KeyEventResult.ignored;
    }
    if (isSpace) {
      _markInteracted();
      toggleLocalPlayback(
        context,
        c,
        path: path,
        fileId: recording.reference.fileId,
      );
      return KeyEventResult.handled;
    }
    if (c.playingPath != path) return KeyEventResult.ignored;
    if (!(c.duration > Duration.zero || c.position > Duration.zero)) {
      return KeyEventResult.ignored;
    }
    _markInteracted();
    c.seekBy(
      isLeft
          ? const Duration(seconds: -5)
          : const Duration(seconds: 5),
    );
    return KeyEventResult.handled;
  }
}

/// Restrained breathing record dot for the live hero.
///
/// The pulse only runs while a take is actually live and the platform has
/// not asked for reduced motion; otherwise the dot renders static.
class _BreathingDot extends StatefulWidget {
  const _BreathingDot({
    required this.active,
    required this.color,
    required this.diameter,
  });

  final bool active;
  final Color color;
  final double diameter;

  @override
  State<_BreathingDot> createState() => _BreathingDotState();
}

class _BreathingDotState extends State<_BreathingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  late final Animation<double> _opacity = Tween<double>(
    begin: 0.5,
    end: 1.0,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));
  late final Animation<double> _scale = Tween<double>(
    begin: 0.86,
    end: 1.12,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));

  bool get _reduceMotion => MediaQuery.disableAnimationsOf(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant _BreathingDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimation();
  }

  void _syncAnimation() {
    if (widget.active && !_reduceMotion) {
      if (!_controller.isAnimating) {
        _controller.repeat(reverse: true);
      }
    } else {
      _controller.stop();
      _controller.value = 1;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dot = Container(
      key: const ValueKey('recording-detail-live-dot'),
      width: widget.diameter,
      height: widget.diameter,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    );
    if (!widget.active || _reduceMotion) return dot;
    return FadeTransition(
      opacity: _opacity,
      child: ScaleTransition(scale: _scale, child: dot),
    );
  }
}

/// Live hero shown while an embedded detail pane owns a live take.
///
/// A leaf-only 1 Hz clock: the timer runs only while the controller reports a
/// non-null `activeTakeElapsed` (App-started takes), and each tick rebuilds
/// just this subtree without calling controller methods or `notifyListeners()`.
/// Device-button takes (null elapsed) show no clock but keep the live label.
class _EmbeddedLiveHero extends StatefulWidget {
  const _EmbeddedLiveHero({required this.recording});

  final RecordingViewData recording;

  @override
  State<_EmbeddedLiveHero> createState() => _EmbeddedLiveHeroState();
}

class _EmbeddedLiveHeroState extends State<_EmbeddedLiveHero>
    with WidgetsBindingObserver {
  /// Smallest width kept for the title while the elapsed clock is visible.
  ///
  /// At 2× a 15 pt CJK glyph is 30 pt wide, so 120 pt keeps a readable
  /// four-glyph prefix instead of letting the clock claim the whole row.
  static const double _minTitleWidth = 120;
  static const double _liveDotDiameter = 6;

  Timer? _clock;
  late final MainWindowVisibility _windowVisibility;
  bool? _nativeVisible;
  bool _lifecycleVisible = true;

  static bool _isVisible(AppLifecycleState? state) {
    if (state == null) return true;
    return state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  bool get _windowVisible => _lifecycleVisible && _nativeVisible != false;

  @override
  void initState() {
    super.initState();
    _lifecycleVisible = _isVisible(WidgetsBinding.instance.lifecycleState);
    _windowVisibility = MainWindowVisibility.instance;
    _windowVisibility.attach();
    _nativeVisible = _windowVisibility.visibility.value;
    _windowVisibility.visibility.addListener(_onNativeVisibilityChanged);
    WidgetsBinding.instance.addObserver(this);
    unawaited(_readInitialVisibility());
  }

  Future<void> _readInitialVisibility() async {
    final value = await _windowVisibility.read();
    if (!mounted || value == null) return;
    _applyNativeVisibility(value);
  }

  void _onNativeVisibilityChanged() {
    _applyNativeVisibility(_windowVisibility.visibility.value);
  }

  void _applyNativeVisibility(bool? value) {
    if (!mounted) return;
    final wasVisible = _windowVisible;
    _nativeVisible = value;
    if (wasVisible != _windowVisible) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasVisible = _windowVisible;
    _lifecycleVisible = _isVisible(state);
    if (wasVisible != _windowVisible && mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _windowVisibility.visibility.removeListener(_onNativeVisibilityChanged);
    _windowVisibility.detach();
    _clock?.cancel();
    super.dispose();
  }

  void _syncClock(bool running) {
    if (running) {
      _clock ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _clock?.cancel();
      _clock = null;
    }
  }

  Widget _action({
    required Key key,
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
    bool destructiveTint = false,
  }) {
    final colors = context.appColors;
    final bg = destructiveTint ? colors.recordFill : colors.liveHeroActionBg;
    final fg = destructiveTint ? colors.record : colors.liveHeroActionFg;
    return IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, size: 18),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(
        minWidth: AppLayout.controlMd,
        minHeight: AppLayout.controlMd,
      ),
      style: IconButton.styleFrom(
        minimumSize: const Size.square(AppLayout.controlMd),
        maximumSize: const Size.square(AppLayout.controlMd),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: bg,
        foregroundColor: fg,
        disabledForegroundColor: fg.withValues(alpha: AppOpacity.disabled),
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.controlBorder,
          side: destructiveTint
              ? BorderSide(color: colors.record.withValues(alpha: 0.25))
              : BorderSide.none,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final recording = widget.recording;
    final c = context.watch<RecorderController>();
    final elapsed = c.activeTakeElapsed;
    // An offstage tab inside the shell's IndexedStack keeps this subtree
    // mounted; Visibility.of rebuilds us when the tab hides or returns so the
    // 1 Hz leaf clock only ticks while the hero is actually visible.
    final visible = Visibility.of(context) && _windowVisible;
    final l = context.l10n;
    _syncClock(elapsed != null && visible);
    final busy = c.phase == AppPhase.busy;
    final showPause = c.recording;
    final showStop = c.connected && (c.recording || c.recordingPaused);
    final showActions = showPause || showStop;

    final colors = context.appColors;
    final breathing = c.recording && !c.recordingPaused && visible;
    return Container(
      key: const ValueKey('recording-detail-live-hero'),
      constraints: const BoxConstraints(minHeight: AppLayout.liveHeroHeight),
      decoration: BoxDecoration(
        color: colors.liveHeroBg,
        border: Border(
          bottom: BorderSide(color: colors.liveHeroBorder, width: 1),
        ),
      ),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final fixedWidth =
              _liveDotDiameter +
              AppSpacing.sm +
              (showPause ? AppLayout.controlMd : 0) +
              (showStop
                  ? AppSpacing.xs + AppLayout.controlMd
                  : 0) +
              (elapsed != null ? AppSpacing.sm : 0) +
              (elapsed != null && showActions ? AppSpacing.sm : 0);
          final maxTimerWidth = math.max(
            0.0,
            constraints.maxWidth - fixedWidth - _minTitleWidth,
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _BreathingDot(
                    active: breathing,
                    color: colors.record,
                    diameter: _liveDotDiameter,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Tooltip(
                          message: recording.title,
                          child: Text(
                            recording.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.onLiveHero,
                              fontSize: 15,
                              height: 20 / 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Text(
                          recordingTakeLabel(
                            RecordingTakeState.live,
                            l10n: l,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppType.meta.copyWith(
                            color: colors.onLiveHeroMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (elapsed != null) ...[
                    const SizedBox(width: AppSpacing.sm),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxTimerWidth),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          formatRecordedDuration(elapsed),
                          key: const ValueKey('recording-detail-live-timer'),
                          maxLines: 1,
                          softWrap: false,
                          style: AppType.timer.copyWith(
                            color: colors.onLiveHero,
                          ),
                        ),
                      ),
                    ),
                    if (showActions) const SizedBox(width: AppSpacing.sm),
                  ],
                  if (showPause)
                    _action(
                      key: const ValueKey('pause-recording'),
                      tooltip: l.detailPause,
                      icon: Icons.pause_rounded,
                      onPressed: busy ? null : c.pauseRecord,
                    ),
                  if (showStop) ...[
                    const SizedBox(width: AppSpacing.xs),
                    _action(
                      key: const ValueKey('stop-recording'),
                      tooltip: l.detailEnd,
                      icon: Icons.stop_rounded,
                      onPressed: busy ? null : c.stopRecord,
                      destructiveTint: true,
                    ),
                  ],
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              SizedBox(
                height: 12,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: LiveLevelBars(
                    level: c.liveInputLevel,
                    activeColor: colors.waveOnLiveHero,
                    idleColor: colors.waveIdleOnLiveHero,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Horizontal x of the detail content column for a window [width].
///
/// Mirrors [_detailColumn]: 20 pt outer padding around a centred
/// [AppLayout.contentMaxWidth] column. The narrow AppBar uses the same value
/// so its title and actions sit on the transcript edge.
double _detailContentInset(double width) {
  const outerPadding = 20.0;
  const frameWidth = AppLayout.contentMaxWidth + outerPadding * 2;
  return outerPadding + math.max(0, (width - frameWidth) / 2);
}

/// AppBar back affordance for the narrow detail route.
///
/// Always a [BackButton] so the localised 'Back' tooltip (and `pageBack()` in
/// tests) keeps working. With a ≥56 pt content inset the 48 pt control hugs
/// the title edge; below that the AppBar's 56 pt slot is kept and the button
/// stays centred in it.
Widget _detailBackButton(double inset) {
  final back = BackButton(style: IconButton.styleFrom(iconSize: 28));
  if (inset < 56) return back;
  return Align(
    alignment: Alignment.centerRight,
    child: SizedBox(width: 48, child: back),
  );
}

/// Page-aligned content column used by the detail chrome (pane header,
/// device-delete line, narrow-window meta line and transport).
///
/// The reader body keeps its historical 760 frame + 20 padding (720 content),
/// so this column reproduces the same left edge: a 20 outer padding followed
/// by a 720 max-width, centred. `heightFactor: 1` keeps it shrink-wrapped in
/// the bounded `Scaffold.bottomNavigationBar` slot.
Widget _detailColumn({
  Key? key,
  required Widget child,
  EdgeInsetsGeometry padding = const EdgeInsets.symmetric(horizontal: 20),
}) {
  return Padding(
    key: key,
    padding: padding,
    child: Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: AppLayout.contentMaxWidth),
        child: child,
      ),
    ),
  );
}

/// One read-only line showing the controller's device-delete decision.
///
/// Copy comes from [deviceDeleteStatusLabel]; this widget adds only a status
/// icon and a warning tone for unresolved decisions. It has no actions: the
/// detail page must never retry, re-request a manifest or delete from here.
class _DeviceDeleteStatusLine extends StatelessWidget {
  const _DeviceDeleteStatusLine({required this.status});

  final DeviceDeleteStatus status;

  @override
  Widget build(BuildContext context) {
    final unresolved =
        status.stage == DeviceDeleteStage.pending ||
        status.stage == DeviceDeleteStage.unknown;
    final color = unresolved ? context.appColors.warning : context.appColors.textSecondary;
    return _detailColumn(
      key: const ValueKey('device-delete-status'),
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              switch (status.stage) {
                DeviceDeleteStage.deleted => Icons.delete_outline,
                DeviceDeleteStage.kept => Icons.shield_outlined,
                DeviceDeleteStage.pending => Icons.schedule_outlined,
                DeviceDeleteStage.unknown => Icons.help_outline,
              },
              size: 14,
              color: color,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Tooltip(
              message: deviceDeleteStatusLabel(status, l10n: context.l10n),
              excludeFromSemantics: true,
              child: Text(
                deviceDeleteStatusLabel(status, l10n: context.l10n),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppType.meta.copyWith(color: color),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Progress row for a local-file transcription of this recording.
///
/// Driven by the controller's narrow [ValueListenable] signal (one write per
/// chunk, no global notify), so the transcript body above it does not rebuild
/// per upload.
class _LocalTranscriptionStatus extends StatelessWidget {
  const _LocalTranscriptionStatus({required this.job});

  final LocalTranscriptionProgress job;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final label = job.cancelling
        ? l.libraryCancellingTranscription
        : job.starting
        ? l.libraryPreparingTranscription
        : l.libraryTranscribingPercent(
            (job.fraction * 100).round().clamp(0, 100),
          );
    return _detailColumn(
      key: const ValueKey('local-transcription-progress'),
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TickerMode(
                  enabled: !MediaQuery.disableAnimationsOf(context),
                  child: LinearProgressIndicator(
                    value: job.starting || job.cancelling
                        ? null
                        : job.fraction,
                    minHeight: 3,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Tooltip(
                  message: label,
                  excludeFromSemantics: true,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.meta.copyWith(
                      color: context.appColors.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          TextButton(
            key: const ValueKey('local-transcription-cancel'),
            onPressed: job.cancelling
                ? null
                : () =>
                      context.read<RecorderController>().cancelLocalTranscription(),
            child: Text(job.cancelling ? l.detailCancelling : l.commonCancel),
          ),
        ],
      ),
    );
  }
}

/// Replaces the player for a legacy `<id>.opus.bin` row.
///
/// The bytes are still encrypted, so playback would either fail or play
/// noise. Sharing/delete stay available elsewhere; this strip only explains
/// why there is no transport and where a real copy can come from.
class _EncryptedRawNotice extends StatelessWidget {
  const _EncryptedRawNotice();

  @override
  Widget build(BuildContext context) {
    return Material(
      key: const ValueKey('recording-detail-encrypted-raw'),
      color: context.appColors.bgCard,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Center(
            // `heightFactor: 1` keeps the strip shrink-wrapped: a plain Center
            // expands to the Scaffold's loose max height and the opaque
            // Material then covered the whole page (including the AppBar).
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Text(
                context.l10n.detailEncryptedRawNotice,
                textAlign: TextAlign.center,
                style: AppType.meta.copyWith(color: context.appColors.textSecondary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Paragraphs are created lazily, with independent source/translation positions.
/// One transcript segment row: timestamp pill, reading text, active and hover
/// backgrounds. The hover highlight is local state only (no controller
/// notification).
class _TranscriptSegmentRow extends StatefulWidget {
  const _TranscriptSegmentRow({
    required this.segment,
    required this.index,
    required this.active,
    required this.showTimestamps,
    required this.onSegmentTap,
    this.hasHours = false,
  });

  final TranscriptSegment segment;
  final int index;
  final bool active;
  final bool showTimestamps;
  final ValueChanged<TranscriptSegment>? onSegmentTap;
  final bool hasHours;

  @override
  State<_TranscriptSegmentRow> createState() => _TranscriptSegmentRowState();
}

class _TranscriptSegmentRowState extends State<_TranscriptSegmentRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final timestamp = formatSegmentTimestamp(widget.segment.startMs);
    final hasHours = widget.hasHours || widget.segment.startMs >= 3600000;
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.showTimestamps) ...[
          ConstrainedBox(
            constraints: BoxConstraints(minWidth: hasHours ? 64 : 48),
            child: TextButton(
              key: ValueKey('transcript-segment-timestamp-${widget.index}'),
              onPressed: widget.onSegmentTap == null
                  ? null
                  : () => widget.onSegmentTap!(widget.segment),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.xs,
                  vertical: 3,
                ),
                minimumSize: const Size(0, 0),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                alignment: Alignment.topLeft,
                foregroundColor: widget.active
                    ? colors.accent
                    : colors.textSecondary,
                backgroundColor: widget.active
                    ? colors.accentSoft
                    : colors.surfaceAlt,
                disabledForegroundColor: colors.textMuted,
                disabledBackgroundColor: colors.surfaceAlt,
                shape: const RoundedRectangleBorder(
                  borderRadius: AppRadius.chipBorder,
                ),
                textStyle: const TextStyle(
                  fontFamily: 'Menlo',
                  fontFamilyFallback: ['monospace'],
                  fontSize: 13,
                  height: 1.4,
                  fontWeight: FontWeight.w500,
                ),
              ),
              child: Text(timestamp, maxLines: 1, softWrap: false),
            ),
          ),
          const SizedBox(width: AppSpacing.md),
        ],
        Expanded(
          child: Text(
            widget.segment.text,
            style: TextStyle(
              fontSize: 18,
              height: 1.65,
              color: colors.textPrimary,
            ),
          ),
        ),
      ],
    );
    final decoration = widget.active
        ? BoxDecoration(
            color: colors.accentSoft,
            borderRadius: AppRadius.rowBorder,
          )
        : _hovered
        ? BoxDecoration(
            color: colors.hover,
            borderRadius: AppRadius.rowBorder,
          )
        : null;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Container(
        key: ValueKey('transcript-segment-${widget.index}'),
        decoration: decoration,
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
        child: row,
      ),
    );
  }
}

class RecordingTextReader extends StatefulWidget {
  const RecordingTextReader({
    super.key,
    required this.text,
    required this.live,
    this.visible = true,
    this.header,
    this.onSelectionChanged,
    this.onUserScroll,
    this.segments,
    this.liveDraftText,
    this.showTimestamps = true,
    this.onSegmentTap,
    this.playbackPosition,
  });
  final String text;
  final bool live;
  final bool visible;
  final Widget? header;
  final List<TranscriptSegment>? segments;
  final String? liveDraftText;
  final bool showTimestamps;
  final ValueChanged<TranscriptSegment>? onSegmentTap;
  final ValueListenable<Duration>? playbackPosition;

  /// Called when the user scrolls the reader manually (never on automatic
  /// live-follow jumps).
  final VoidCallback? onUserScroll;

  /// Called when the selected text changes; true when the selection contains
  /// non-whitespace text. The detail page uses it to keep keyboard playback
  /// shortcuts from swallowing keys while transcript text is selected.
  final ValueChanged<bool>? onSelectionChanged;

  @override
  State<RecordingTextReader> createState() => _RecordingTextReaderState();
}

class _RecordingTextReaderState extends State<RecordingTextReader> {
  final _scroll = ScrollController();
  bool _following = true;
  late List<String> _paragraphs;

  @override
  void initState() {
    super.initState();
    _paragraphs = _split(widget.text);
    _follow();
  }

  static List<String> _split(String text) {
    final paragraphs = <String>[];
    for (final line in splitPlainTextForDisplay(text)) {
      // Some services emit an entire recording as one line. Bound paragraph
      // size too, so a long unpunctuated transcript still lays out lazily.
      var runes = line.runes.toList();
      while (runes.length > 1200) {
        var end = 1200;
        for (var index = 1199; index > 800; index--) {
          if (' \u3002\uFF01\uFF1F.!?'.runes.contains(runes[index])) {
            end = index + 1;
            break;
          }
        }
        paragraphs.add(String.fromCharCodes(runes.take(end)));
        runes = runes.sublist(end);
      }
      if (runes.isNotEmpty) paragraphs.add(String.fromCharCodes(runes));
    }
    return paragraphs;
  }

  @override
  void didUpdateWidget(RecordingTextReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _paragraphs = _split(widget.text);
      _follow();
    } else if (oldWidget.segments != widget.segments ||
        oldWidget.liveDraftText != widget.liveDraftText) {
      _follow();
    } else if (!oldWidget.visible && widget.visible) {
      _follow();
    }
  }

  void _follow([int remaining = 6]) {
    if (!widget.live || !widget.visible || !_following) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_following || !widget.visible) {
        return;
      }
      final target = _scroll.position.maxScrollExtent;
      if ((_scroll.offset - target).abs() < 1) return;
      _scroll.jumpTo(target);
      // Lazy variable-height paragraphs can refine their extent after a jump.
      if (remaining > 0) _follow(remaining - 1);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Widget _buildSegment(
    TranscriptSegment segment,
    int index,
    bool active,
    bool hasHours,
  ) {
    return _TranscriptSegmentRow(
      segment: segment,
      index: index,
      active: active,
      showTimestamps: widget.showTimestamps,
      onSegmentTap: widget.onSegmentTap,
      hasHours: hasHours,
    );
  }

  Widget _buildDraft(String draft) => Text(
    draft,
    key: const ValueKey('transcript-live-draft'),
    style: TextStyle(
      fontSize: 18,
      height: 1.65,
      color: context.appColors.textSecondary,
      fontStyle: FontStyle.italic,
    ),
  );

  Widget _buildList(
    BuildContext context,
    Duration? playbackPosition,
    List<TranscriptSegment>? segments,
    bool hasSegments,
    String draft,
    bool useSegments,
  ) {
    final header = widget.header;
    final headerCount = header == null ? 0 : 1;
    int? activeSegmentIndex;
    if (hasSegments && playbackPosition != null) {
      final ms = playbackPosition.inMilliseconds;
      for (var index = 0; index < segments!.length; index++) {
        final segment = segments[index];
        if (ms >= segment.startMs && ms < segment.endMs) {
          activeSegmentIndex = index;
          break;
        }
      }
    }
    final hasHours =
        hasSegments && segments!.any((segment) => segment.startMs >= 3600000);
    final contentCount = hasSegments
        ? segments!.length + (draft.isEmpty ? 0 : 1)
        : useSegments
        ? 1
        : _paragraphs.length;
    final itemCount = headerCount + contentCount;
    return ListView.builder(
      key: ValueKey('recording-text-scroll-${widget.key}'),
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(20, 12, 20, widget.live ? 80 : 20),
      itemCount: itemCount,
      itemBuilder: (context, index) {
        final isHeader = headerCount == 1 && index == 0;
        final contentIndex = index - headerCount;
        final isLast = index == itemCount - 1;
        Widget child;
        if (isHeader) {
          child = header!;
        } else if (hasSegments) {
          if (contentIndex < segments!.length) {
            child = _buildSegment(
              segments[contentIndex],
              contentIndex,
              activeSegmentIndex == contentIndex,
              hasHours,
            );
          } else {
            child = _buildDraft(draft);
          }
        } else if (useSegments) {
          child = _buildDraft(draft);
        } else {
          child = Text(
            _paragraphs[contentIndex],
            style: TextStyle(
              fontSize: 18,
              height: 1.65,
              color: context.appColors.textPrimary,
            ),
          );
        }
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: SizedBox(
              width: double.infinity,
              child: Padding(
                padding: EdgeInsets.only(
                  bottom: isHeader || isLast ? 0 : 16,
                ),
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final segments = widget.segments;
    final hasSegments = segments != null && segments.isNotEmpty;
    final draft = widget.liveDraftText?.trim() ?? '';
    final useSegments = hasSegments || draft.isNotEmpty;
    final positionListenable = hasSegments ? widget.playbackPosition : null;
    final list = positionListenable == null
        ? _buildList(
            context,
            null,
            segments,
            hasSegments,
            draft,
            useSegments,
          )
        : ValueListenableBuilder<Duration>(
            valueListenable: positionListenable,
            builder: (context, position, _) => _buildList(
              context,
              position,
              segments,
              hasSegments,
              draft,
              useSegments,
            ),
          );
    return Stack(
      children: [
        NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0) {
              if (notification.direction != ScrollDirection.idle) {
                widget.onUserScroll?.call();
              }
              if (widget.live && _scroll.hasClients) {
                final following =
                    notification.direction == ScrollDirection.forward
                    ? false
                    : _scroll.position.extentAfter < 96;
                if (_following != following) {
                  setState(() => _following = following);
                }
              }
            }
            return false;
          },
          child: Scrollbar(
            controller: _scroll,
            child: SelectionArea(
              onSelectionChanged: widget.onSelectionChanged == null
                  ? null
                  : (content) => widget.onSelectionChanged!(
                      (content?.plainText ?? '').trim().isNotEmpty,
                    ),
              child: list,
            ),
          ),
        ),
        if (widget.live && !_following)
          Positioned(
            right: 20,
            bottom: 16,
            child: FilledButton.icon(
              key: const ValueKey('follow-latest'),
              onPressed: () {
                setState(() => _following = true);
                _follow();
              },
              icon: const Icon(Icons.arrow_downward_rounded),
              label: Text(context.l10n.detailFollowLatest),
            ),
          ),
      ],
    );
  }
}

class _LiveControls extends StatelessWidget {
  const _LiveControls({required this.takeState});
  final RecordingTakeState takeState;
  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final connected = c.connected;
    final busy = c.phase == AppPhase.busy;
    // A dropped link cannot resume/stop the device-owned take, so the only
    // actionable entry there is reconnecting. Live keeps its pause control
    // (the local take is still buffered) and unknown-online keeps stop.
    final showConnect =
        !connected &&
        (takeState == RecordingTakeState.paused ||
            takeState == RecordingTakeState.unknown);
    final showPause = takeState == RecordingTakeState.live && c.recording;
    final showResume = connected && takeState == RecordingTakeState.paused;
    final showStop =
        connected &&
        (takeState == RecordingTakeState.paused ||
            takeState == RecordingTakeState.unknown ||
            (takeState == RecordingTakeState.live &&
                (c.recording || c.recordingPaused)));
    // Legacy views may only set `audioLocked`; they used to keep the saving
    // copy, so keep it rather than rendering an empty bar.
    final l = context.l10n;
    final label = takeState == RecordingTakeState.none
        ? l.recordingSavingTake
        : recordingControlsLabel(takeState, l10n: l);
    return Container(
      // Same 1 px top separator as the file transport: the border is painted
      // by the Container so the opaque Material cannot cover it.
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: context.appColors.border)),
      ),
      child: Material(
        color: context.appColors.bgCard,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                Text(
                  label,
                  style: TextStyle(color: context.appColors.textSecondary),
                ),
                if (showConnect)
                  FilledButton.icon(
                    key: const ValueKey('connect-device'),
                    onPressed: () => showScanDevicesSheet(context),
                    icon: const Icon(Icons.radar_rounded),
                    label: Text(l.menuConnectDevice),
                  ),
                if (showPause)
                  FilledButton.icon(
                    key: const ValueKey('pause-recording'),
                    onPressed: busy ? null : c.pauseRecord,
                    icon: const Icon(Icons.pause_rounded),
                    label: Text(l.detailPause),
                  ),
                if (showResume)
                  FilledButton.icon(
                    key: const ValueKey('resume-recording'),
                    onPressed: busy ? null : c.resumeRecord,
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(l.commonResume),
                  ),
                if (showStop)
                  OutlinedButton.icon(
                    key: const ValueKey('stop-recording'),
                    style: OutlinedButton.styleFrom(
                      // Recording transport, not destructive delete.
                      foregroundColor: context.appColors.record,
                    ),
                    onPressed: busy ? null : c.stopRecord,
                    icon: const Icon(Icons.stop_rounded, size: 18),
                    label: Text(l.detailEnd),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyRecording extends StatelessWidget {
  const _EmptyRecording({
    super.key,
    required this.recording,
    required this.unknown,
    required this.hasDeviceDownload,
    this.asrEnabled = false,
    this.localAsrEngine = false,
    this.localEngineStarting = false,
    this.showTranscribeAction = false,
    this.onTranscribe,
    this.offlineModelLabel,
  });
  final RecordingViewData recording;
  final bool unknown;
  final bool hasDeviceDownload;
  final bool asrEnabled;
  final bool localAsrEngine;
  final bool localEngineStarting;
  final bool showTranscribeAction;
  final VoidCallback? onTranscribe;
  final String? offlineModelLabel;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final hint = Text(
      emptyRecordingHint(
        recording,
        unknown: unknown,
        hasDeviceDownload: hasDeviceDownload,
        asrEnabled: asrEnabled,
        localAsrEngine: localAsrEngine,
        localEngineStarting: localEngineStarting,
        l10n: l,
      ),
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: 16,
        height: 1.5,
        color: context.appColors.textSecondary,
      ),
    );
    if (!showTranscribeAction) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 32),
        child: hint,
      );
    }
    final modelLabel = offlineModelLabel?.trim();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          hint,
          const SizedBox(height: AppSpacing.md),
          FilledButton.icon(
            key: const ValueKey('detail-empty-transcribe'),
            onPressed: onTranscribe,
            icon: const Icon(Icons.subtitles_outlined, size: 18),
            label: Text(l.detailEmptyTranscribe),
          ),
          if (modelLabel != null && modelLabel.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              modelLabel,
              key: const ValueKey('detail-empty-offline-model'),
              textAlign: TextAlign.center,
              style: AppType.secondary.copyWith(
                color: context.appColors.textMuted,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DeviceDownload extends StatelessWidget {
  const _DeviceDownload({
    required this.recording,
    required this.onDownloadAndTranscribe,
  });
  final RecordingViewData recording;
  final Future<void> Function(OfflineFileEntry file) onDownloadAndTranscribe;

  /// Pull one device file and surface a failure once it is known.
  ///
  /// The controller keeps a single [RecorderController.errorMessage], so a
  /// message that was already there before the tap is not this attempt's
  /// failure. Success is silent (the page simply gains a local path).
  static Future<void> _download(
    BuildContext context,
    RecorderController controller,
    OfflineFileEntry file,
  ) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final before = controller.errorMessage;
    await controller.downloadFileOverBle(file);
    if (controller.hasLocalExportCopy(file.fileId)) return;
    final error = controller.errorMessage;
    if (error == null || error == before) return;
    final activeMessenger =
        (context.mounted ? ScaffoldMessenger.maybeOf(context) : null) ??
        messenger;
    if (activeMessenger == null || !activeMessenger.mounted) return;
    activeMessenger.showSnackBar(SnackBar(content: Text(error)));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final c = context.watch<RecorderController>();
    final id = recording.reference.fileId;
    if (id == null) return const SizedBox.shrink();
    final file = c.files.where((file) => file.fileId == id).firstOrNull;
    final downloading = c.activeBleDownloadFileId == id;
    final progress = c.bleDownloadProgress;
    final ownProgress = progress != null && progress.fileId == id
        ? progress
        : null;
    final showDownloadAndTranscribe =
        c.connected && c.asrConfigured && file != null && !downloading;
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        children: [
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              FilledButton.icon(
                onPressed: c.connected
                    ? (file != null && c.canDownloadOverBle && !downloading
                          ? () => _download(context, c, file)
                          : null)
                    : () => showScanDevicesSheet(context),
                icon: Icon(
                  c.connected ? Icons.download_rounded : Icons.radar_rounded,
                ),
                label: Text(
                  !c.connected
                      ? l.menuConnectDevice
                      : downloading
                      ? l.detailDownloading
                      : l.detailDownloadRecording,
                ),
              ),
              if (showDownloadAndTranscribe)
                ValueListenableBuilder<LocalTranscriptionProgress?>(
                  valueListenable: c.localTranscription,
                  builder: (context, job, _) {
                    final enabled =
                        c.canDownloadOverBle &&
                        job == null &&
                        !c.batchTranscriptionActive;
                    return OutlinedButton.icon(
                      key: const ValueKey(
                        'detail-device-download-and-transcribe',
                      ),
                      onPressed: enabled
                          ? () => onDownloadAndTranscribe(file)
                          : null,
                      icon: const Icon(Icons.subtitles_outlined, size: 18),
                      label: Text(l.libraryDownloadAndTranscribe),
                    );
                  },
                ),
            ],
          ),
          if (downloading) ...[
            const SizedBox(height: 12),
            TickerMode(
              enabled: !MediaQuery.disableAnimationsOf(context),
              child: LinearProgressIndicator(
                value: ownProgress?.fraction,
                minHeight: 3,
              ),
            ),
            if (ownProgress != null) ...[
              const SizedBox(height: 6),
              Text(
                ownProgress.expected > 0
                    ? l.detailReceivedKnown(
                        StorageSummary.formatBytes(ownProgress.received),
                        StorageSummary.formatBytes(ownProgress.expected),
                      )
                    : l.detailReceivedUnknownSize(
                        StorageSummary.formatBytes(ownProgress.received),
                      ),
                style: AppType.meta.copyWith(color: context.appColors.textMuted),
              ),
            ],
            if (c.canCancelBleDownload) ...[
              const SizedBox(height: 4),
              TextButton(
                key: const ValueKey('device-detail-cancel-download'),
                onPressed: c.cancelBleDownload,
                child: Text(l.libraryCancelDownload),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.label,
    required this.initialName,
    required this.maxLength,
    required this.validate,
    this.inputKey,
  });
  final String title;
  final String label;
  final String initialName;
  final int maxLength;
  final String Function(String) validate;
  final Key? inputKey;
  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _input = TextEditingController(text: widget.initialName);
  String? _error;
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      Navigator.pop(context, widget.validate(_input.text));
    } on ArgumentError catch (error) {
      setState(() => _error = error.message?.toString());
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.title),
    content: TextField(
      key: widget.inputKey,
      controller: _input,
      autofocus: true,
      maxLength: widget.maxLength,
      decoration: InputDecoration(
        labelText: widget.label,
        errorText: _error,
        counterText: '',
      ),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(context.l10n.commonCancel),
      ),
      FilledButton(
        onPressed: _submit,
        child: Text(context.l10n.librarySave),
      ),
    ],
  );
}
