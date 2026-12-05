import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/widgets.dart';

/// One-time disclosure for the already-shipped 「用完删除设备录音」 setting.
///
/// It explains what the existing policy deletes and how to turn it off. It is
/// a disclosure, not a consent gate: rendering or dismissing it never changes
/// the delete policy, pending candidates or the settings switch. The banner
/// disappears until the user re-enables auto-delete if they had turned it off,
/// and stays gone after dismissal (persisted by the controller).
class AutoDeleteNoticeBanner extends StatelessWidget {
  const AutoDeleteNoticeBanner({super.key, this.controller});

  /// Optional injection for focused tests. Home/Files pass the controller they
  /// already watch; null falls back to the ambient [Provider].
  final RecorderController? controller;

  static const String title = '用完删除设备录音（已开启）';

  /// Two-line summary for the Files header card. The full disclosure stays in
  /// [message] behind 「详情」 so the card cannot push the storage overview out
  /// of the bounded (45 %) header.
  static const String summary = '仅 App 开始并正常结束、本地副本完整时删除；其余保留。';

  static const String message =
      '这是已有设置，不是本次更新新增的删除行为。仅当本次录音由本 App 开始并正常结束、'
      '且 Mac 本地副本完整校验通过时，才会删除设备内的这份录音。\n'
      '设备按键开始的录音、暂停过或断连过的录音一律保留；Mac 副本和文字稿始终保留。\n'
      '可在「设置 → 录音保留」关闭该功能；关闭这张卡片后不再提示。';

  @override
  Widget build(BuildContext context) {
    // `read` does not subscribe; [ListenableBuilder] is the single listener, so
    // the card also disappears on acknowledgement when a caller injects the
    // controller and its parent does not rebuild.
    final c = controller ?? context.read<RecorderController>();
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        if (!c.shouldShowAutoDeleteNotice) return const SizedBox.shrink();
        return Padding(
          // The parent Files header can scroll; the banner only needs to
          // separate itself from the export/storage cards below.
          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
          child: InlineBanner(
            key: const ValueKey('auto-delete-notice'),
            title: title,
            message: summary,
            color: AppColors.accent,
            icon: Icons.info_outline_rounded,
            // The header above the storage card is height-bounded, so the card
            // keeps a two-line summary and moves the three-paragraph
            // disclosure into a scrollable details dialog.
            maxLines: 2,
            onDetails: () => _showNoticeDetails(context),
            // A persistent explanation is not a transient alert: do not
            // re-announce it every time the controller notifies (the realtime
            // take streams at ~50 Hz).
            liveRegion: false,
            onDismiss: c.acknowledgeAutoDeleteNotice,
          ),
        );
      },
    );
  }
}

/// Full disclosure for the summary card: identical copy to [message], in a
/// bounded scroll view so it stays readable at 320 pt / 2× text.
Future<void> _showNoticeDetails(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text(AutoDeleteNoticeBanner.title),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.5,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('auto-delete-notice-details-scroll'),
          child: SelectableText(
            AutoDeleteNoticeBanner.message,
            key: const ValueKey('auto-delete-notice-details'),
            style: AppType.body,
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}
