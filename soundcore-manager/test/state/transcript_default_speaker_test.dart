// Localized default diarized-speaker labels and the "is this the default
// label?" predicate, while stored transcript prefixes stay locale-independent.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/transcript_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('default speaker label follows the supplied catalog', () {
    expect(transcriptDefaultSpeakerLabel('1', l10n: zh), '说话人 1');
    expect(transcriptDefaultSpeakerLabel('1', l10n: zh), zh.transcriptDefaultSpeaker('1'));
    expect(transcriptDefaultSpeakerLabel('1', l10n: en), 'Speaker 1');
    expect(transcriptDefaultSpeakerLabel('1', l10n: en), en.transcriptDefaultSpeaker('1'));
    expect(
      transcriptDefaultSpeakerLabel('12', l10n: zh),
      isNot(transcriptDefaultSpeakerLabel('12', l10n: en)),
    );
    expect(transcriptDefaultSpeakerLabel('12', l10n: en), contains('12'));
  });

  test('the default label parameter follows AppL10n.current', () {
    expect(transcriptDefaultSpeakerLabel('2'), zh.transcriptDefaultSpeaker('2'));
    AppL10n.apply(const Locale('en'));
    expect(transcriptDefaultSpeakerLabel('2'), en.transcriptDefaultSpeaker('2'));
    expect(transcriptDefaultSpeakerLabel('2'), 'Speaker 2');
  });

  test('isTranscriptDefaultSpeakerLabel matches only the active locale label',
      () {
    expect(isTranscriptDefaultSpeakerLabel('说话人 1', '1', l10n: zh), isTrue);
    expect(isTranscriptDefaultSpeakerLabel('说话人 1', '1', l10n: en), isFalse);
    expect(isTranscriptDefaultSpeakerLabel('Speaker 1', '1', l10n: en), isTrue);
    expect(isTranscriptDefaultSpeakerLabel('Speaker 1', '1', l10n: zh), isFalse);
    expect(
      isTranscriptDefaultSpeakerLabel('说话人 1', '2', l10n: zh),
      isFalse,
    );
    expect(
      isTranscriptDefaultSpeakerLabel('张三', '1', l10n: zh),
      isFalse,
      reason: 'an alias is not the default speaker label',
    );

    AppL10n.apply(const Locale('en'));
    expect(isTranscriptDefaultSpeakerLabel('Speaker 2', '2'), isTrue);
    expect(isTranscriptDefaultSpeakerLabel('说话人 2', '2'), isFalse);
  });

  test('speaker extraction localizes default labels while parsing the stored '
      'Chinese prefix', () {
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
  });

  test('speaker alias application stays locale-independent', () {
    const raw = '说话人 1：你好\n正文里提到说话人 1：但不是标签\n说话人 2：再见';
    const aliases = {'1': '张三'};
    AppL10n.apply(const Locale('en'));
    expect(
      applyTranscriptSpeakerAliases(raw, aliases),
      '张三：你好\n正文里提到说话人 1：但不是标签\n说话人 2：再见',
    );
  });
}
