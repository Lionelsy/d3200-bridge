import 'package:material_ui/material_ui.dart';

import '../../l10n/app_l10n.dart';

/// Asks before a local-file transcription overwrites an existing transcript.
///
/// Shared by the detail page and the library context menu so both paths warn
/// with exactly the same words and the same cancel/confirm keys. Returns
/// `false` when the user dismisses the dialog without confirming.
Future<bool> confirmLocalTranscribe(BuildContext context) async {
  final l = context.l10n;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text(l.transcribeConfirmTitle),
      content: Text(l.transcribeConfirmBody),
      actions: [
        TextButton(
          key: const ValueKey('transcribe-cancel'),
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l.commonCancel),
        ),
        FilledButton(
          key: const ValueKey('transcribe-confirm'),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l.transcribeContinue),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}
