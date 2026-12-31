import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../widgets/widgets.dart';

/// One-time disclosure for the already-shipped 「用完自动清理设备录音」 setting.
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

  /// Current-locale title. Kept as a static getter for existing callers and
  /// tests; prefer [titleFor] inside widgets that already resolved a locale.
  static String get title => titleFor(AppL10n.current);

  static String titleFor(AppLocalizations l) => l.homeAutoDeleteNoticeTitle;

  /// Current-locale [summary]. See [title].
  static String get summary => summaryFor(AppL10n.current);

  /// Two-line summary for the Files header card. The full disclosure stays in
  /// [message] behind 「详情」 so the card cannot push the storage overview out
  /// of the bounded (45 %) header.
  static String summaryFor(AppLocalizations l) => l.homeAutoDeleteNoticeSummary;

  /// Current-locale [message]. See [title].
  static String get message => messageFor(AppL10n.current);

  static String messageFor(AppLocalizations l) => l.homeAutoDeleteNoticeMessage;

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
        final l = context.l10n;
        return Padding(
          // The parent Files header can scroll; the banner only needs to
          // separate itself from the export/storage cards below.
          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
          child: InlineBanner(
            key: const ValueKey('auto-delete-notice'),
            title: titleFor(l),
            message: summaryFor(l),
            color: context.appColors.accent,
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
    builder: (dialogContext) {
      final l = dialogContext.l10n;
      return AlertDialog(
        title: Text(AutoDeleteNoticeBanner.titleFor(l)),
        content: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.5,
          ),
          child: SingleChildScrollView(
            key: const ValueKey('auto-delete-notice-details-scroll'),
            child: SelectableText(
              AutoDeleteNoticeBanner.messageFor(l),
              key: const ValueKey('auto-delete-notice-details'),
              style: AppType.body.copyWith(color: context.appColors.textPrimary),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l.commonClose),
          ),
        ],
      );
    },
  );
}
