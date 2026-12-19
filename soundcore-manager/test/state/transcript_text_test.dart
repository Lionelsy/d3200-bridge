import 'dart:io';

import 'package:anker_recorder/state/transcript_text.dart';
import 'package:flutter_test/flutter_test.dart';

/// Reads the files screen library: the parent file plus every part in
/// `lib/ui/screens/files_screen/`, joined in deterministic order (parent
/// first, then parts sorted by path).
String _filesScreenSource() {
  final parts = Directory('lib/ui/screens/files_screen')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    'lib/ui/screens/files_screen.dart',
    ...parts.map((file) => file.path),
  ].map((path) => File(path).readAsStringSync()).join('\n');
}

void main() {
  group('historical speaker labels', () {
    test('extracts unique speakers in first-appearance order with aliases', () {
      final speakers = extractTranscriptSpeakers(
        '说话人 2：先说\n说话人 1：后说\n说话人 2：再说',
        aliases: const {'2': '张三'},
      );

      expect(speakers.map((speaker) => speaker.id), ['2', '1']);
      expect(speakers.map((speaker) => speaker.defaultLabel), [
        '说话人 2',
        '说话人 1',
      ]);
      expect(speakers.map((speaker) => speaker.displayLabel), ['张三', '说话人 1']);
    });

    test('applies aliases only to matching line-start speaker prefixes', () {
      const raw = '说话人 1：你好\n正文里提到说话人 1：但不是标签\n说话人 2：再见\n说话人 1：补充';

      expect(
        applyTranscriptSpeakerAliases(raw, const {'1': '张三'}),
        '张三：你好\n正文里提到说话人 1：但不是标签\n说话人 2：再见\n张三：补充',
      );
    });

    test('blank and unknown aliases fall back to the stored label', () {
      const raw = '说话人 1：你好\n说话人 2：再见';
      final speakers = extractTranscriptSpeakers(
        raw,
        aliases: const {'1': '   ', '3': '不存在'},
      );

      expect(speakers.map((speaker) => speaker.displayLabel), [
        '说话人 1',
        '说话人 2',
      ]);
      expect(
        applyTranscriptSpeakerAliases(raw, const {'1': '', '2': '   '}),
        raw,
      );
    });

    test('no speakers and no aliases leave the text untouched', () {
      expect(extractTranscriptSpeakers(''), isEmpty);
      expect(extractTranscriptSpeakers('普通正文'), isEmpty);
      expect(applyTranscriptSpeakerAliases('普通正文', const {}), '普通正文');
    });
  });

  group('legacy transcript normalization', () {
    test('converts the legacy <end> marker to a paragraph break', () {
      expect(
        normalizeSttText('说话人 1：第一行<end>说话人 1：第二行'),
        '说话人 1：第一行\n说话人 1：第二行',
      );
    });

    test('tidies whitespace without dropping line structure', () {
      expect(
        normalizeSttText('  first   line  \n\n\n\n  second\tline  '),
        'first line\n\nsecond line',
      );
    });

    test('keeps already-clean historical text stable', () {
      const text = '说话人 1：你好\n\n说话人 2：再见';
      expect(normalizeSttText(text), text);
      expect(normalizeSttText('   '), isEmpty);
    });

    test('list and detail do not re-normalize an already-normalized text', () {
      // recordingView().text is normalized in transcriptForPath/FileId. The
      // row only needs a 2-line preview and the detail page only displays it;
      // a second full-string pass is pure cost and must not come back.
      final files = _filesScreenSource();
      expect(files, isNot(contains('cleanTranscript(recording.text)')));
      final detail = File(
        'lib/ui/screens/recording_detail_screen.dart',
      ).readAsStringSync();
      expect(detail, isNot(contains('normalizeSttText(recording.text)')));
    });
  });
}
