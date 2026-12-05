import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../protocol/models.dart';
import '../../state/device_delete_status.dart';
import '../../state/export_catalog.dart';
import '../../state/recorder_controller.dart';
import '../../state/storage_summary.dart';
import '../../state/transcript_text.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../recording_presentation.dart';
import '../widgets/inline_player.dart';
import '../widgets/scan_sheet.dart';

class RecordingDetailScreen extends StatefulWidget {
  const RecordingDetailScreen({
    super.key,
    required this.reference,
    this.embedded = false,
  });

  final RecordingReference reference;

  /// Wide/medium workbench pane form: no Scaffold/AppBar or back button, a
  /// 52 pt pane header, and the existing body/transport below it.
  final bool embedded;

  @override
  State<RecordingDetailScreen> createState() => _RecordingDetailScreenState();
}

class _RecordingDetailScreenState extends State<RecordingDetailScreen> {
  bool _showTranslation = false;

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _share(RecordingViewData recording) async {
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    try {
      final paths = await context
          .read<RecorderController>()
          .prepareLocalSharePaths([path]);
      if (paths.isEmpty) throw StateError('录音文件不存在');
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
      _notice('无法分享：${error.failed.length} 个文件无法导出');
    } catch (error) {
      _notice('无法分享，请重试');
    }
  }

  Future<void> _save(RecordingViewData recording) async {
    if (recording.audioLocked || recording.path == null) return;
    if (Platform.isIOS) return _share(recording);
    try {
      final destination = await getDirectoryPath(
        confirmButtonText: '保存',
        canCreateDirectories: true,
      );
      if (destination == null || !mounted) return;
      final result = await context.read<RecorderController>().saveLocalCopies([
        recording.path!,
      ], destination);
      _notice(
        result.failed.isEmpty
            ? '已保存录音${result.transcripts > 0 ? '和文字稿' : ''}'
            : '保存失败，请重试',
      );
    } catch (error) {
      _notice('无法保存，请重试');
    }
  }

  Future<void> _rename(RecordingViewData recording) async {
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    final label = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(
        title: '重命名录音',
        label: '录音名称',
        initialName: ExportCatalog.editableLabelFromPath(path),
        maxLength: 100,
        validate: (value) {
          ExportCatalog.renamedFileName(path, value);
          return value.trim();
        },
      ),
    );
    if (label == null || !mounted) return;
    try {
      await context.read<RecorderController>().renameLocalExport(path, label);
    } catch (error) {
      _notice('无法重命名，请检查名称后重试');
    }
  }

  Future<void> _speakers(RecordingViewData recording) async {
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
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Text(
                  '说话人姓名',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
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
        title: '重命名说话人',
        label: '说话人姓名',
        initialName: speaker.displayLabel,
        maxLength: 40,
        inputKey: const ValueKey('speaker-name-input'),
        validate: (value) {
          final name = value
              .trim()
              .replaceFirst(RegExp(r'[:：]\s*$'), '')
              .trimRight();
          if (name.isEmpty) throw ArgumentError('请输入说话人姓名');
          return name;
        },
      ),
    );
    if (name == null || !mounted) return;
    try {
      await controller.renameTranscriptSpeaker(path, speaker.id, name);
    } catch (error) {
      _notice('无法保存姓名，请重试');
    }
  }

  @override
  void didUpdateWidget(RecordingDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reference.key != widget.reference.key) {
      _showTranslation = false;
    }
  }

  Widget _shareButton(
    RecordingViewData recording,
    bool fileReady, {
    bool compact = false,
  }) {
    return IconButton(
      tooltip: '分享录音',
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
    return PopupMenuButton<String>(
      tooltip: '更多操作',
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
          case 'speakers':
            _speakers(recording);
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'rename',
          enabled: fileReady,
          child: const Text('重命名'),
        ),
        PopupMenuItem(
          value: 'save',
          enabled: fileReady,
          child: const Text('保存录音'),
        ),
        if (hasSpeakers)
          PopupMenuItem(
            value: 'speakers',
            enabled: fileReady,
            child: const Text('说话人姓名'),
          ),
      ],
    );
  }

  String _detailMeta(RecordingViewData recording, RecordingTakeState state) {
    final id = recording.reference.fileId;
    if (id != null) {
      final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
      String two(int value) => value.toString().padLeft(2, '0');
      final dateText =
          '${date.year}-${two(date.month)}-${two(date.day)}'
          ' · ${two(date.hour)}:${two(date.minute)}';
      // An unrenamed recording's title is already the date/time; repeating it
      // in the meta line would show the same timestamp twice.
      final path = recording.path;
      final hasEditableLabel =
          path != null && ExportCatalog.editableLabelFromPath(path).isNotEmpty;
      return hasEditableLabel ? '$dateText · D3200' : 'D3200';
    }
    final label = recordingTakeLabel(state);
    return label.isEmpty ? 'soundcore Work' : '$label · soundcore Work';
  }

  Widget _embeddedHeader(
    RecordingViewData recording,
    RecordingTakeState state,
    bool fileReady,
    bool hasSpeakers,
  ) {
    // 52 pt at 1.0, but the title/meta stack must grow with large text scales
    // instead of overflowing a fixed height (spec 9.3: minHeight, never height).
    return ConstrainedBox(
      key: const ValueKey('recording-detail-pane-header'),
      constraints: const BoxConstraints(minHeight: 52),
      child: _detailColumn(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Row(
          children: [
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    recording.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.pageTitle,
                  ),
                  Text(
                    _detailMeta(recording, state),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.meta,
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
    );
  }

  /// B1 live hero (visual spec §6.5): 88 pt dark teal band with the take
  /// identity, one control set, and a static level baseline. No elapsed or
  /// peak data is invented; with no metering the five 3×12 bars stay static.
  Widget _embeddedLiveHero(RecordingViewData recording) {
    final c = context.watch<RecorderController>();
    final busy = c.phase == AppPhase.busy;
    final showPause = c.recording;
    final showStop = c.connected && (c.recording || c.recordingPaused);

    Widget action({
      required Key key,
      required String tooltip,
      required IconData icon,
      required VoidCallback? onPressed,
    }) => IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, size: 18),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
      style: IconButton.styleFrom(
        minimumSize: const Size.square(28),
        maximumSize: const Size.square(28),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: Colors.white.withValues(alpha: 0.14),
        foregroundColor: Colors.white,
        shape: const RoundedRectangleBorder(
          borderRadius: AppRadius.controlBorder,
        ),
      ),
    );

    return Container(
      key: const ValueKey('recording-detail-live-hero'),
      constraints: const BoxConstraints(minHeight: AppLayout.liveHeroHeight),
      color: AppColors.hero,
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  color: AppColors.record,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      recording.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        height: 20 / 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      recordingTakeLabel(RecordingTakeState.live),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.meta.copyWith(
                        color: Colors.white.withValues(alpha: 0.72),
                      ),
                    ),
                  ],
                ),
              ),
              if (showPause)
                action(
                  key: const ValueKey('pause-recording'),
                  tooltip: '暂停',
                  icon: Icons.pause_rounded,
                  onPressed: busy ? null : c.pauseRecord,
                ),
              if (showStop) ...[
                const SizedBox(width: AppSpacing.xs),
                action(
                  key: const ValueKey('stop-recording'),
                  tooltip: '结束',
                  icon: Icons.stop_rounded,
                  onPressed: busy ? null : c.stopRecord,
                ),
              ],
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          SizedBox(
            height: 12,
            child: Row(
              children: [
                for (var i = 0; i < 5; i++) ...[
                  if (i > 0) const SizedBox(width: AppSpacing.xs),
                  Container(
                    width: 3,
                    height: 12,
                    color: Colors.white.withValues(alpha: 0.35),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final recording = c.recordingView(widget.reference);
    final translated = recording.translation?.text ?? '';
    final hasTranslation = translated.isNotEmpty;
    // `recording.text` already went through normalizeSttText +
    // applyTranscriptSpeakerAliases in transcriptForPath/FileId. Running the
    // whole-string normalizer again here costs O(text) on every rebuild.
    final source = recording.text;
    final text = _showTranslation && hasTranslation ? translated : source;
    // One derived state drives the header, the empty hint, the device download
    // and the bottom controls, so they cannot disagree about the same take.
    final unknown = c.deviceTakeMayBeOpen;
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
                _detailMeta(recording, takeState),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.meta,
              ),
            ),
          ),
        Align(
          alignment: Alignment.center,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
              child: Row(
                children: [
                  if (hasTranslation)
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: SegmentedButton<bool>(
                          segments: const [
                            ButtonSegment(value: false, label: Text('原文')),
                            ButtonSegment(value: true, label: Text('译文')),
                          ],
                          selected: {_showTranslation},
                          showSelectedIcon: false,
                          onSelectionChanged: (value) =>
                              setState(() => _showTranslation = value.first),
                        ),
                      ),
                    )
                  else
                    Expanded(
                      child: Text(
                        recordingDetailHeaderLabel(takeState),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: AppColors.textSecondary),
                      ),
                    ),
                  IconButton(
                    tooltip: _showTranslation && hasTranslation
                        ? '复制译文'
                        : '复制原文',
                    onPressed: text.isEmpty
                        ? null
                        : () async {
                            await Clipboard.setData(ClipboardData(text: text));
                            _notice(
                              _showTranslation && hasTranslation
                                  ? '已复制译文'
                                  : '已复制原文',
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
                  visible: translation == (_showTranslation && hasTranslation),
                  header: !hasReaderHeader || (translation && !hasTranslation)
                      ? null
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (source.isEmpty && translated.isEmpty)
                              _EmptyRecording(
                                key: const ValueKey('empty-recording'),
                                recording: recording,
                                unknown: unknown,
                                hasDeviceDownload: deviceDownloadVisible,
                              ),
                            if (deviceDownloadVisible)
                              _DeviceDownload(recording: recording),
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
            decoration: const BoxDecoration(
              border: Border(top: BorderSide(color: AppColors.border)),
            ),
            child: Material(
              color: AppColors.bgCard,
              child: SafeArea(
                top: false,
                child: _detailColumn(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: InlinePlayer(
                    path: recording.path!,
                    fileId: recording.reference.fileId,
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
      return Container(
        key: ValueKey('recording-detail-${widget.reference.key}'),
        color: AppColors.bg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (liveHero)
              _embeddedLiveHero(recording)
            else
              _embeddedHeader(recording, takeState, fileReady, hasSpeakers),
            Expanded(child: content),
            if (!liveHero && transport != null) transport,
          ],
        ),
      );
    }

    // §4.6 narrow header: the title, meta and actions share the transcript
    // column edge. The inset is the exact x of `_detailColumn` below.
    final inset = _detailContentInset(MediaQuery.sizeOf(context).width);
    final canPop = ModalRoute.of(context)?.canPop ?? false;
    return Scaffold(
      key: ValueKey('recording-detail-${widget.reference.key}'),
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        // The implicit leading would keep its own 56 pt slot; both branches
        // below own the slot so the title lands on the content edge.
        automaticallyImplyLeading: false,
        // Narrow panes can fit a 48 pt back affordance inside the content
        // inset; below that the slot falls back to the 56 pt default and the
        // title stops tracking the column (the body still starts at 20).
        leadingWidth: canPop ? math.max(56.0, inset) : 0,
        leading: canPop ? _detailBackButton(inset) : null,
        titleSpacing: canPop ? 0 : inset,
        title: Text(
          recording.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actionsPadding: EdgeInsets.only(right: inset),
        actions: [
          _shareButton(recording, fileReady),
          _moreButton(recording, fileReady, hasSpeakers),
        ],
      ),
      body: content,
      bottomNavigationBar: transport,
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
    final color = unresolved ? AppColors.warning : AppColors.textSecondary;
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
            child: Text(
              deviceDeleteStatusLabel(status),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.meta.copyWith(color: color),
            ),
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
      color: AppColors.bgCard,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Text(
                '加密未解密，不可播放 · 可在设备端重新下载',
                textAlign: TextAlign.center,
                style: AppType.meta.copyWith(color: AppColors.textSecondary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Paragraphs are created lazily, with independent source/translation positions.
class RecordingTextReader extends StatefulWidget {
  const RecordingTextReader({
    super.key,
    required this.text,
    required this.live,
    this.visible = true,
    this.header,
  });
  final String text;
  final bool live;
  final bool visible;
  final Widget? header;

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
    for (final line in text.split(RegExp(r'\n+'))) {
      if (line.trim().isEmpty) continue;
      // Some services emit an entire recording as one line. Bound paragraph
      // size too, so a long unpunctuated transcript still lays out lazily.
      var runes = line.runes.toList();
      while (runes.length > 1200) {
        var end = 1200;
        for (var index = 1199; index > 800; index--) {
          if (' 。！？.!?'.runes.contains(runes[index])) {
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

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0 && widget.live && _scroll.hasClients) {
              final following =
                  notification.direction == ScrollDirection.forward
                  ? false
                  : _scroll.position.extentAfter < 96;
              if (_following != following) {
                setState(() => _following = following);
              }
            }
            return false;
          },
          child: Scrollbar(
            controller: _scroll,
            child: SelectionArea(
              child: ListView.builder(
                key: ValueKey('recording-text-scroll-${widget.key}'),
                controller: _scroll,
                padding: EdgeInsets.fromLTRB(20, 12, 20, widget.live ? 80 : 20),
                itemCount: _paragraphs.length + (widget.header == null ? 0 : 1),
                itemBuilder: (context, index) => Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: SizedBox(
                      width: double.infinity,
                      child: Padding(
                        padding: EdgeInsets.only(
                          bottom:
                              (widget.header != null && index == 0) ||
                                  index ==
                                      _paragraphs.length +
                                          (widget.header == null ? 0 : 1) -
                                          1
                              ? 0
                              : 16,
                        ),
                        child: widget.header != null && index == 0
                            ? widget.header!
                            : Text(
                                _paragraphs[index -
                                    (widget.header == null ? 0 : 1)],
                                style: const TextStyle(
                                  fontSize: 18,
                                  height: 1.65,
                                  color: AppColors.textPrimary,
                                ),
                              ),
                      ),
                    ),
                  ),
                ),
              ),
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
              label: const Text('最新内容'),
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
    final label = takeState == RecordingTakeState.none
        ? '正在保存录音'
        : recordingControlsLabel(takeState);
    return Container(
      // Same 1 px top separator as the file transport: the border is painted
      // by the Container so the opaque Material cannot cover it.
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Material(
        color: AppColors.bgCard,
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
                  style: const TextStyle(color: AppColors.textSecondary),
                ),
                if (showConnect)
                  FilledButton.icon(
                    key: const ValueKey('connect-device'),
                    onPressed: () => showScanDevicesSheet(context),
                    icon: const Icon(Icons.radar_rounded),
                    label: const Text('连接设备'),
                  ),
                if (showPause)
                  FilledButton.icon(
                    key: const ValueKey('pause-recording'),
                    onPressed: busy ? null : c.pauseRecord,
                    icon: const Icon(Icons.pause_rounded),
                    label: const Text('暂停'),
                  ),
                if (showResume)
                  FilledButton.icon(
                    key: const ValueKey('resume-recording'),
                    onPressed: busy ? null : c.resumeRecord,
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('继续'),
                  ),
                if (showStop)
                  OutlinedButton.icon(
                    key: const ValueKey('stop-recording'),
                    style: OutlinedButton.styleFrom(
                      // Recording transport, not destructive delete.
                      foregroundColor: AppColors.record,
                    ),
                    onPressed: busy ? null : c.stopRecord,
                    icon: const Icon(Icons.stop_rounded, size: 18),
                    label: const Text('结束'),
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
  });
  final RecordingViewData recording;
  final bool unknown;
  final bool hasDeviceDownload;
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Text(
        emptyRecordingHint(
          recording,
          unknown: unknown,
          hasDeviceDownload: hasDeviceDownload,
        ),
        textAlign: TextAlign.center,
        style: const TextStyle(
          fontSize: 16,
          height: 1.5,
          color: AppColors.textSecondary,
        ),
      ),
    );
  }
}

class _DeviceDownload extends StatelessWidget {
  const _DeviceDownload({required this.recording});
  final RecordingViewData recording;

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
    final before = controller.errorMessage;
    await controller.downloadFileOverBle(file);
    if (!context.mounted) return;
    if (controller.hasLocalExportCopy(file.fileId)) return;
    final error = controller.errorMessage;
    if (error == null || error == before) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final id = recording.reference.fileId;
    if (id == null) return const SizedBox.shrink();
    final file = c.files.where((file) => file.fileId == id).firstOrNull;
    final downloading = c.activeBleDownloadFileId == id;
    final progress = c.bleDownloadProgress;
    final ownProgress = progress != null && progress.fileId == id
        ? progress
        : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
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
                  ? '连接设备'
                  : downloading
                  ? '下载中…'
                  : '下载录音',
            ),
          ),
          if (downloading) ...[
            const SizedBox(height: 12),
            LinearProgressIndicator(value: ownProgress?.fraction, minHeight: 3),
            if (ownProgress != null) ...[
              const SizedBox(height: 6),
              Text(
                ownProgress.expected > 0
                    ? '已收 ${StorageSummary.formatBytes(ownProgress.received)}'
                          ' / ${StorageSummary.formatBytes(ownProgress.expected)}'
                    : '已收 ${StorageSummary.formatBytes(ownProgress.received)}'
                          '（大小未知）',
                style: AppType.meta,
              ),
            ],
            if (c.canCancelBleDownload) ...[
              const SizedBox(height: 4),
              TextButton(
                key: const ValueKey('device-detail-cancel-download'),
                onPressed: c.cancelBleDownload,
                child: const Text('取消下载'),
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
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存')),
    ],
  );
}
