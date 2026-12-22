import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/generated/app_localizations_en.dart';
import 'package:anker_recorder/l10n/generated/app_localizations_zh.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const List<String> _generatedFiles = <String>[
  'lib/l10n/generated/app_localizations.dart',
  'lib/l10n/generated/app_localizations_zh.dart',
  'lib/l10n/generated/app_localizations_en.dart',
];

const Set<String> _enCjkWhitelist = <String>{
  'settingsLanguageTitle',
  'settingsLanguageZh',
};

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

final RegExp _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]');
final RegExp _fullWidthPunctuation = RegExp(r'[\u3000-\u303f\uff00-\uffef]');
final RegExp _localizationsImport = RegExp(
  r'''^\s*(?:import|export)\s+['"]package:flutter_localizations/''',
  multiLine: true,
);

void main() {
  test('all three generated localization files exist and are non-empty', () {
    for (final path in _generatedFiles) {
      final file = File(path);
      expect(
        file.existsSync(),
        isTrue,
        reason: '$path must be checked in so builds need not regenerate it',
      );
      expect(file.readAsStringSync().trim(), isNotEmpty);
    }
  });

  test('generated base imports flutter_localizations and intl as expected', () {
    final base = File(_generatedFiles.first).readAsStringSync();
    expect(
      base,
      contains(
        "import 'package:flutter_localizations/flutter_localizations.dart';",
      ),
    );
    expect(base, contains("import 'package:intl/intl.dart' as intl;"));
    expect(base, contains('class AppLocalizations'));
    expect(base, contains('lookupAppLocalizations'));
    expect(base, contains('SynchronousFuture<AppLocalizations>'));
  });

  test('hand-written lib sources never import package:flutter_localizations', () {
    final lib = Directory('lib');
    expect(lib.existsSync(), isTrue);
    final dartFiles = lib
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .toList();
    expect(dartFiles.length, greaterThanOrEqualTo(70));

    final generatedSeen = <String>{};
    final offenders = <String>[];
    for (final file in dartFiles) {
      final path = file.path.replaceAll('\\', '/');
      if (path.startsWith('lib/l10n/generated/')) {
        generatedSeen.add(path);
        continue;
      }
      final source = file.readAsStringSync();
      if (_localizationsImport.hasMatch(source)) {
        offenders.add(path);
      }
    }
    expect(
      generatedSeen,
      containsAll(_generatedFiles),
      reason: 'positive control: the generated directory was walked',
    );
    expect(
      offenders,
      isEmpty,
      reason:
          'app code uses GlobalMaterialLocalizations from material_ui; only '
          'generated files may import package:flutter_localizations: $offenders',
    );
  });

  test('generated English strings contain no CJK except the two pinned keys', () {
    final source = File(_generatedFiles.last).readAsStringSync();
    final parsed = _parseGeneratedStrings(source);
    expect(parsed.length, greaterThanOrEqualTo(65));
    expect(parsed['settingsLanguageTitle'], '语言 / Language');
    expect(parsed['settingsLanguageZh'], '简体中文');
    expect(parsed['settingsLanguageSystem'], 'Follow system');
    expect(parsed['settingsLanguageEn'], 'English');

    for (final entry in parsed.entries) {
      if (_enCjkWhitelist.contains(entry.key)) continue;
      expect(
        _cjk.hasMatch(entry.value),
        isFalse,
        reason:
            'generated English string ${entry.key} contains CJK '
            '("${entry.value}"); a missing translation silently falls back '
            'to the Chinese template',
      );
    }

    // No CJK anywhere else in the generated English file (comments included).
    final stripped = source
        .replaceAll("'语言 / Language'", '')
        .replaceAll("'简体中文'", '');
    expect(
      _cjk.hasMatch(stripped),
      isFalse,
      reason: 'unexpected CJK outside the two pinned strings',
    );
    expect(
      _fullWidthPunctuation.hasMatch(stripped),
      isFalse,
      reason:
          'the English generated code must not contain full-width punctuation',
    );
  });

  test('generated classes, locale names and supported locales are correct', () {
    expect(
      AppLocalizations.supportedLocales,
      containsAll(const <Locale>[Locale('zh'), Locale('en')]),
    );
    expect(AppL10n.supportedLocales, const <Locale>[
      Locale('zh'),
      Locale('en'),
    ]);
    expect(
      lookupAppLocalizations(const Locale('zh')),
      isA<AppLocalizationsZh>(),
    );
    expect(
      lookupAppLocalizations(const Locale('en')),
      isA<AppLocalizationsEn>(),
    );

    final zh = AppLocalizationsZh();
    final en = AppLocalizationsEn();
    expect(zh.localeName, 'zh');
    expect(en.localeName, 'en');
    expect(zh.settingsLanguageSystem, '跟随系统');
    expect(en.settingsLanguageSystem, 'Follow system');
    expect(zh.errorSaveFailed('boom'), '保存失败：boom');
    expect(en.errorSaveFailed('boom'), 'Save failed: boom');

    final zhSource = File(_generatedFiles[1]).readAsStringSync();
    final enSource = File(_generatedFiles[2]).readAsStringSync();
    expect(
      zhSource,
      contains('class AppLocalizationsZh extends AppLocalizations'),
    );
    expect(
      enSource,
      contains('class AppLocalizationsEn extends AppLocalizations'),
    );
  });

  test('generated local engine upgrade copy matches the ARB catalogs', () {
    final zh = AppLocalizationsZh();
    final en = AppLocalizationsEn();
    expect(zh.settingsAsrLocalTierLightweight, '轻量 / 快速');
    expect(en.settingsAsrLocalTierLightweight, 'Lightweight / fast');
    expect(zh.settingsAsrLocalTierDefault, '默认（中文 / 中英）');
    expect(en.settingsAsrLocalTierDefault, 'Default (Chinese / mixed)');
    expect(zh.settingsAsrLocalTierFlagship, '旗舰（中文 / 中英）');
    expect(en.settingsAsrLocalTierFlagship, 'Flagship (Chinese / mixed)');
    expect(zh.settingsAsrLocalTierDialect, '粤语 / 方言');
    expect(en.settingsAsrLocalTierDialect, 'Cantonese / dialects');
    expect(zh.settingsAsrLocalTierMultilingual, '多语言');
    expect(en.settingsAsrLocalTierMultilingual, 'Multilingual');
    expect(zh.settingsAsrLocalModelUpgraded, '本地引擎模型已升级，需要重新下载');
    expect(
      en.settingsAsrLocalModelUpgraded,
      'Local engine models were upgraded. Download them again.',
    );
    expect(zh.settingsAsrLocalFilesLine(9), '共 9 个文件');
    expect(en.settingsAsrLocalFilesLine(9), '9 files');
    expect(zh.settingsAsrLocalContextLabel, '热词 / 上下文（可选）');
    expect(en.settingsAsrLocalContextLabel, 'Hotwords / context (optional)');
    expect(zh.settingsAsrLocalContextHint, '例如：专有名词、人名或领域词');
    expect(
      en.settingsAsrLocalContextHint,
      'For example: names, products, or domain terms',
    );
    expect(zh.settingsAsrLocalContextHelp, '仅 Qwen3-ASR 模型使用热词与上下文，其他模型会忽略。');
    expect(
      en.settingsAsrLocalContextHelp,
      'Used by Qwen3-ASR models only; other models ignore it.',
    );

    final enParsed = _parseGeneratedStrings(
      File(_generatedFiles.last).readAsStringSync(),
    );
    for (final entry in enParsed.entries) {
      expect(
        entry.value,
        isNot(contains("'")),
        reason:
            'generated English ${entry.key} must use curly quotes, not a '
            'straight apostrophe: "${entry.value}"',
      );
    }
    for (final key in <String>[
      'settingsAsrLocalTierLightweight',
      'settingsAsrLocalTierDefault',
      'settingsAsrLocalTierFlagship',
      'settingsAsrLocalTierDialect',
      'settingsAsrLocalTierMultilingual',
      'settingsAsrLocalModelUpgraded',
      'settingsAsrLocalFilesLine',
      'settingsAsrLocalContextLabel',
      'settingsAsrLocalContextHint',
      'settingsAsrLocalContextHelp',
    ]) {
      expect(
        enParsed.containsKey(key),
        isTrue,
        reason: 'generated English accessor missing for $key',
      );
      expect(
        enParsed[key],
        isNot(contains("'")),
        reason: 'generated English value for $key must not use straight quotes',
      );
    }
  });

  test('generated localization files contain no forbidden tokens', () {
    final hits = <String>[];
    for (final path in _generatedFiles) {
      final lower = File(path).readAsStringSync().toLowerCase();
      for (final token in _forbiddenTokens) {
        if (lower.contains(token.toLowerCase())) {
          hits.add('$path <- "$token"');
        }
      }
    }
    expect(
      hits,
      isEmpty,
      reason:
          'generated code is scanned by the local-runtime audits:\n'
          '${hits.join('\n')}',
    );
  });
}

Map<String, String> _parseGeneratedStrings(String source) {
  final result = <String, String>{};
  final getters = RegExp(
    r"String get (\w+) =>\s*'((?:[^'\\]|\\.)*)';",
    dotAll: true,
  );
  for (final match in getters.allMatches(source)) {
    result[match.group(1)!] = match.group(2)!;
  }
  final methods = RegExp(
    r"String (\w+)\([^)]*\)\s*\{\s*return\s+'((?:[^'\\]|\\.)*)';\s*\}",
    dotAll: true,
  );
  for (final match in methods.allMatches(source)) {
    result[match.group(1)!] = match.group(2)!;
  }
  return result;
}
