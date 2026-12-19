part of '../settings_screen.dart';

/// Row-end secondary text action: 32 pt tall, with the label flush to the
/// content column's right edge.
///
/// The shared [TextButton] theme pads 12 pt on both sides, which leaves the
/// visible label short of the switches and hairlines in the same column. The
/// 8 pt left padding keeps the tap target clear of the text it follows.
const ButtonStyle _rowActionStyle = ButtonStyle(
  minimumSize: WidgetStatePropertyAll(Size(0, AppLayout.controlMd)),
  padding: WidgetStatePropertyAll(
    EdgeInsets.only(left: AppSpacing.sm, right: 0),
  ),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

void _showSettingsToast(BuildContext context, String text) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

class _SettingsSwitch extends StatelessWidget {
  const _SettingsSwitch({
    super.key,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.subtitleColor = AppColors.textSecondary,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  /// Usually [AppColors.textSecondary]; a row whose subtitle carries a
  /// degraded/failed reason passes [AppColors.warning] or [AppColors.danger].
  final Color subtitleColor;

  @override
  Widget build(BuildContext context) {
    // Merge the title/subtitle with the Switch's own `toggled` semantics so a
    // screen reader announces "自动传输 … 开关，开" instead of a bare toggle.
    return MergeSemantics(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: AppType.rowTitle),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: subtitleColor,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          // A 40×24 slot keeps the 24 pt track level with the title's first
          // line instead of stretching the row to the Material switch's 48 pt
          // tap target. [AppSwitch] keeps a real Material `Switch` so the
          // shared switchTheme colours and the type the settings tests tap
          // stay in place.
          const SizedBox(width: AppSpacing.md),
          AppSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}
