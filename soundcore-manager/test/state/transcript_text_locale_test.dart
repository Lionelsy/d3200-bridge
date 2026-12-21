// Transcript text helpers localize speaker defaults and alias decisions while
// stored transcript prefixes and normalization stay locale-independent.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/transcript_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('default speaker labels use zh/en catalog copy', () {
    expect(transcriptDefaultSpeakerLabel('1'), '说话人 1');
    expect(transcriptDefaultSpeakerLabel('1'), zh.transcriptDefaultSpeaker('1'));
    expect(transcriptDefaultSpeakerLabel('1', l10n: en), 'Speaker 1');
    expect(transcriptDefaultSpeakerLabel('12', l10n: en), 'Speaker 12');
    expect(
      transcriptDefaultSpeakerLabel('12', l10n: en),
      isNot(transcriptDefaultSpeakerLabel('12', l10n: zh)),
    );
    expect(_cjk.hasMatch(transcriptDefaultSpeakerLabel('1', l10n: en)), isFalse);
  });

  test('default label defaults to the runtime locale and reacts to switch', () {
    expect(transcriptDefaultSpeakerLabel('2'), zh.transcriptDefaultSpeaker('2'));
    AppL10n.apply(const Locale('en'));
    expect(transcriptDefaultSpeakerLabel('2'), en.transcriptDefaultSpeaker('2'));
    expect(transcriptDefaultSpeakerLabel('2'), 'Speaker 2');
    expect(
      isTranscriptDefaultSpeakerLabel('Speaker 2', '2'),
      isTrue,
    );
    expect(
      isTranscriptDefaultSpeakerLabel('说话人 2', '2'),
      isFalse,
    );
  });

  test('isTranscriptDefaultSpeakerLabel is locale-specific and rejects aliases',
      () {
    expect(isTranscriptDefaultSpeakerLabel('说话人 1', '1', l10n: zh), isTrue);
    expect(isTranscriptDefaultSpeakerLabel('说话人 1', '1', l10n: en), isFalse);
    expect(isTranscriptDefaultSpeakerLabel('Speaker 1', '1', l10n: en), isTrue);
    expect(isTranscriptDefaultSpeakerLabel('Speaker 1', '1', l10n: zh), isFalse);
    expect(isTranscriptDefaultSpeakerLabel('张三', '1', l10n: zh), isFalse);
    expect(isTranscriptDefaultSpeakerLabel('Speaker 2', '1', l10n: en), isFalse);
  });

  test('speaker extraction parses stored prefixes and localizes defaults', () {
    const raw = '说话人 2：先说\n说话人 1：后说\n说话人 2：再说';

    final zhSpeakers = extractTranscriptSpeakers(raw);
    expect(zhSpeakers.map((s) => s.id), ['2', '1']);
    expect(zhSpeakers.map((s) => s.defaultLabel), ['说话人 2', '说话人 1']);
    expect(zhSpeakers.map((s) => s.displayLabel), ['说话人 2', '说话人 1']);

    AppL10n.apply(const Locale('en'));
    final enSpeakers = extractTranscriptSpeakers(
      raw,
      aliases: const {'2': 'Alice'},
    );
    expect(enSpeakers.map((s) => s.id), ['2', '1']);
    expect(enSpeakers.map((s) => s.defaultLabel), ['Speaker 2', 'Speaker 1']);
    expect(enSpeakers.map((s) => s.displayLabel), ['Alice', 'Speaker 1']);
    for (final speaker in enSpeakers) {
      expect(_cjk.hasMatch(speaker.defaultLabel), isFalse);
      expect(_cjk.hasMatch(speaker.displayLabel), isFalse);
    }
  });

  test('alias application and normalization stay locale-independent', () {
    const raw = '说话人 1：你好\n正文里提到说话人 1：但不是标签\n说话人 2：再见';
    const aliased = '张三：你好\n正文里提到说话人 1：但不是标签\n说话人 2：再见';
    expect(applyTranscriptSpeakerAliases(raw, const {'1': '张三'}), aliased);

    AppL10n.apply(const Locale('en'));
    expect(applyTranscriptSpeakerAliases(raw, const {'1': '张三'}), aliased);
    expect(
      normalizeSttText('说话人 1：第一行<end>说话人 1：第二行'),
      '说话人 1：第一行\n说话人 1：第二行',
    );
    expect(
      normalizeSttText('  first   line  \n\n\n\n  second\tline  '),
      'first line\n\nsecond line',
    );
  });
}
