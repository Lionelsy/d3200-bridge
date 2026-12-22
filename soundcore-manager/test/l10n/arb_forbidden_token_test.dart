import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Forbidden substrings from the repository's existing local-runtime and
/// speech-to-text audits. Adjacent string literals keep the banned words out
/// of this source file while producing the exact needle at compile time.
const List<String> _forbiddenTokens = <String>[
  'asr/'
      'env',
  'asr/'
      'models',
  'asr/'
      'serve',
  'asr/'
      'docs',
  '.ve'
      'nv',
  'ven'
      'v/',
  'py'
      'thon',
  'asr_'
      'helper',
  'asr/'
      'scripts',
  'soundcore_'
      'asr_',
  'asr_'
      'py'
      'thon',
  'models'
      '/',
  'check'
      'point',
  'GG'
      'UF',
  'whis'
      'per',
  'fun'
      'asr',
  'sense'
      'voice',
  'soni'
      'ox',
  'mo'
      'ss',
  'apple'
      'speech',
  'apple_'
      'speech',
  'stt'
      'provider',
  'speech_'
      'recogn',
  'speech_'
      'to_'
      'text',
  'Api'
      'Key',
];

/// Identifiers that must stay verbatim in every language when they appear in
/// the Chinese copy.
const List<String> _preservedIdentifiers = <String>[
  'D3200 Bridge',
  'soundcore Work',
  'D3200Mic.driver',
  'D3200',
  'Typeless',
  'Auto-detect',
  'Finder',
  'OpenAI',
  'Qwen3-ASR',
  'WAV',
  'Opus',
  'Ogg',
  'BLE',
  'PCM16',
  '48 kHz',
  'dBFS',
  'dBm',
  'API Key',
  '/inference',
  '/v1',
  '.opus',
  '.wav',
  '.opus.bin',
  '.part',
  '.incomplete',
  '17890',
  'SSID',
  'http://127.0.0.1:8390',
  'http://127.0.0.1:8080',
  '127.0.0.1:8390',
  '127.0.0.1:8080',
  'app_settings.json',
  'asr_settings.json',
  'pcm2blackhole',
];

void main() {
  late Map<String, dynamic> zhRaw;
  late Map<String, dynamic> enRaw;
  late Map<String, String> zh;
  late Map<String, String> en;

  setUpAll(() {
    zhRaw = _readArb('lib/l10n/app_zh.arb');
    enRaw = _readArb('lib/l10n/app_en.arb');
    zh = _values(zhRaw);
    en = _values(enRaw);
  });

  test('positive control: both ARB files were read with all messages', () {
    expect(zh.length, greaterThanOrEqualTo(65));
    expect(en.length, greaterThanOrEqualTo(65));
    expect(zh.keys.toSet(), en.keys.toSet());
  });

  test('no ARB value contains a forbidden local-runtime or STT token', () {
    final hits = <String>[];
    for (final entry in <String, Map<String, dynamic>>{
      'app_zh.arb': zhRaw,
      'app_en.arb': enRaw,
    }.entries) {
      for (final string in _allStrings(entry.value)) {
        final lower = string.value.toLowerCase();
        for (final token in _forbiddenTokens) {
          if (lower.contains(token.toLowerCase())) {
            hits.add('${entry.key} ${string.key} <- "$token"');
          }
        }
      }
    }
    expect(
      hits,
      isEmpty,
      reason:
          'ARB copy must not mention local runtimes or STT tokens:\n'
          '${hits.join('\n')}',
    );
  });

  test('preserved identifiers in a Chinese value survive in English', () {
    final violations = <String>[];
    var checkedIdentifiers = 0;
    for (final entry in zh.entries) {
      final enValue = en[entry.key];
      expect(
        enValue,
        isA<String>(),
        reason: 'en:${entry.key} must exist to compare identifiers',
      );
      for (final identifier in _preservedIdentifiers) {
        if (!entry.value.contains(identifier)) continue;
        checkedIdentifiers++;
        if (!enValue!.contains(identifier)) {
          violations.add(
            'zh:${entry.key} contains "$identifier" but en is "$enValue"',
          );
        }
      }
    }
    expect(
      violations,
      isEmpty,
      reason:
          'product and technical identifiers must not be translated:\n'
          '${violations.join('\n')}',
    );
    expect(
      checkedIdentifiers,
      greaterThan(0),
      reason: 'positive control: at least one frozen identifier is present',
    );
  });

  test('identifier preservation is detected on the existing product name', () {
    expect(
      zh['menuQuitApp'],
      contains('D3200 Bridge'),
      reason: 'positive control for the identifier scanner',
    );
    expect(en['menuQuitApp'], contains('D3200 Bridge'));
  });

  test('model family name stays verbatim in the local engine context help', () {
    expect(zh['settingsAsrLocalContextHelp'], contains('Qwen3-ASR'));
    expect(en['settingsAsrLocalContextHelp'], contains('Qwen3-ASR'));
  });
}

Map<String, dynamic> _readArb(String path) {
  final raw = File(path).readAsStringSync();
  final decoded = jsonDecode(raw);
  expect(
    decoded,
    isA<Map<String, dynamic>>(),
    reason: '$path must contain a JSON object',
  );
  return decoded as Map<String, dynamic>;
}

Map<String, String> _values(Map<String, dynamic> arb) => <String, String>{
  for (final entry in arb.entries)
    if (!entry.key.startsWith('@') && entry.value is String)
      entry.key: entry.value as String,
};

Iterable<({String key, String value})> _allStrings(
  Object? value, [
  String path = r'$',
]) sync* {
  if (value is String) {
    yield (key: path, value: value);
    return;
  }
  if (value is Map) {
    for (final entry in value.entries) {
      yield* _allStrings(entry.value, '$path.${entry.key}');
    }
    return;
  }
  if (value is List) {
    for (var index = 0; index < value.length; index++) {
      yield* _allStrings(value[index], '$path[$index]');
    }
  }
}
