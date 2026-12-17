import 'package:material_ui/material_ui.dart';

/// Asks before a local-file transcription overwrites an existing transcript.
///
/// Shared by the detail page and the library context menu so both paths warn
/// with exactly the same words and the same cancel/confirm keys. Returns
/// `false` when the user dismisses the dialog without confirming.
Future<bool> confirmLocalTranscribe(BuildContext context) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: const Text('重新转写？'),
      content: const Text(
        '将用新的转写结果覆盖现有文字稿。旧译文不会再显示（译文数据仍保留在本机）。',
      ),
      actions: [
        TextButton(
          key: const ValueKey('transcribe-cancel'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('transcribe-confirm'),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('继续转写'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}
