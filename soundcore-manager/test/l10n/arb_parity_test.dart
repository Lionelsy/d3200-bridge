import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/generated/app_localizations_en.dart';
import 'package:flutter_test/flutter_test.dart';

/// Frozen Chinese copy for every key introduced with the language foundation.
///
/// These values are the user-visible Chinese strings that existed before the
/// localization layer; changing one would alter the Chinese UI. Native menu
/// strings were frozen from the Swift literals of the same release.
const Map<String, String> _frozenZh = <String, String>{
  'settingsLanguageTitle': '语言 / Language',
  'settingsLanguageSubtitle': '「跟随系统」使用 macOS 的首选语言。',
  'settingsLanguageSystem': '跟随系统',
  'settingsLanguageZh': '简体中文',
  'settingsLanguageEn': 'English',
  'statusAppExiting': 'App 正在退出',
  'errorSaveFailed': '保存失败：{error}',
  'commonCancel': '取消',
  'menuStateConnecting': '正在连接…',
  'menuStateTakeUnknown': '录音状态待确认',
  'menuStateDisconnected': '未连接',
  'menuStateConnected': '已连接',
  'menuBusyPleaseWait': '请稍候',
  'menuStartRecording': '开始录音',
  'menuPauseRecording': '暂停录音',
  'menuResumeRecording': '继续录音',
  'menuStopRecording': '结束录音',
  'menuCancelQueuedStart': '取消自动开始',
  'menuDisconnectDevice': '断开连接',
  'menuBindDevice': '绑定设备',
  'menuUnbindDevice': '解绑设备…',
  'menuConnectDevice': '连接设备',
  'menuConnectMenuTitle': '连接',
  'menuConnectNamed': '连接 {name}',
  'menuBoundSuffix': '{name} 已绑定',
  'menuScanNearby': '扫描附近设备',
  'menuStopScan': '停止扫描',
  'menuShowMainWindow': '显示主窗口',
  'menuOpenWorkbench': '打开工作台',
  'menuMore': '更多…',
  'menuQuitApp': '退出 D3200 Bridge',
  'menuAudioProfileMenuTitle': '声场模式',
  'menuSoundFieldLabel': '声场',
  'menuProfileFar': '远端',
  'menuProfileShirt': '衣领',
  'menuProfileClose': '贴嘴',
  'menuProfileOff': '原声',
  'menuStateRowPrefix': '状态：{value}',
  'menuDeviceRowPrefix': '设备：{value}',
  'menuMicBatteryPrefix': '麦克风电量：{value}',
  'menuBoxBatteryPrefix': '充电盒电量：{value}',
  'menuMicBatteryTooltip': '麦克风电量 {value}',
  'menuBoxBatteryTooltip': '充电盒电量 {value}',
  'menuMicBatteryShort': '麦克风 {value}',
  'menuBoxBatteryShort': '充电盒 {value}',
  'menuBatteryReading': '读取中…',
  'menuBatteryChargingSuffix': '（充电中）',
  'menuBatteryChargingShort': ' 充电中',
  'menuSetDefaultInput': '设为默认输入',
  'menuDefaultInput': '默认输入',
  'menuDefaultInputIsDefault': '已设为默认',
  'menuDefaultInputNotDefault': '非默认',
  'menuDefaultInputUnknown': '未知',
  'menuRowUnavailableSuffix': '（当前不可用）',
  'menuRecentAlerts': '最近提醒',
  'menuBadgeUnread': '有未读提醒',
  'menuAxDevice': '设备 {name}',
  'menuAxListSeparator': '，',
  'menuAxError': '错误：{text}，打开工作台查看',
  'menuUnbindTitle': '确认解绑？',
  'menuUnbindBody1': '解绑命令与飞书相同，payload 00。',
  'menuUnbindBody2': '解绑不会清空录音或恢复出厂。',
  'menuUnbindBody3': '成功后会断开连接。',
  'menuUnbindBody4': '解绑只移除本机的绑定记录，设备上的录音仍会保留。',
  'menuUnbind': '解绑',
};

/// English values with intentional leading/trailing spaces that are concatenated
/// with numbers or text around them. They must survive ARB and generator
/// round-trips byte-for-byte.
const Map<String, String> _frozenWhitespaceValues = <String, String>{
  'zh:menuBatteryChargingShort': ' 充电中',
  'en:menuBatteryChargingShort': ' charging',
  'en:menuBatteryChargingSuffix': ' (charging)',
  'en:menuRowUnavailableSuffix': ' (unavailable)',
  'en:menuAxListSeparator': ', ',
  'en:wifiSheetRejectedListSeparator': ', ',
};

const Set<String> _cjkWhitelist = <String>{
  'settingsLanguageTitle',
  'settingsLanguageZh',
};

final RegExp _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]');
final RegExp _cjkPunctuation = RegExp(r'[\u3000-\u303f\uff00-\uffef]');
final RegExp _placeholder = RegExp(r'\{([A-Za-z][A-Za-z0-9]*)\}');
final RegExp _camelCase = RegExp(r'^[a-z][a-zA-Z0-9]*$');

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

  test('ARB files parse and carry the required keys', () {
    expect(zhRaw, isA<Map<String, dynamic>>());
    expect(enRaw, isA<Map<String, dynamic>>());
    expect(
      zh.length,
      greaterThanOrEqualTo(_frozenZh.length),
      reason: 'the Chinese template must carry every frozen key',
    );
    expect(
      zh.keys.toSet().containsAll(_frozenZh.keys),
      isTrue,
      reason:
          'missing keys: ${_frozenZh.keys.toSet().difference(zh.keys.toSet())}',
    );
  });

  test('zh and en key sets match and every key is camelCase', () {
    expect(
      zh.keys.toSet(),
      en.keys.toSet(),
      reason:
          'missing in en: ${zh.keys.toSet().difference(en.keys.toSet())}; '
          'missing in zh: ${en.keys.toSet().difference(zh.keys.toSet())}',
    );
    for (final key in zh.keys) {
      expect(
        _camelCase.hasMatch(key),
        isTrue,
        reason: 'ARB key "$key" must be camelCase',
      );
    }
  });

  test(
    'metadata keys point at value keys and declare matching placeholders',
    () {
      for (final raw in <Map<String, dynamic>>[zhRaw, enRaw]) {
        for (final key in raw.keys.where((key) => key.startsWith('@'))) {
          if (key == '@@locale') continue;
          expect(
            key.startsWith('@') && raw.containsKey(key.substring(1)),
            isTrue,
            reason: 'metadata "$key" has no matching message key',
          );
        }
      }

      for (final key in zh.keys) {
        final zhPlaceholders = _placeholdersIn(zh[key]!);
        final enPlaceholders = _placeholdersIn(en[key]!);
        expect(
          enPlaceholders,
          zhPlaceholders,
          reason: 'placeholders for "$key" differ between zh and en',
        );

        final meta = zhRaw['@$key'];
        if (zhPlaceholders.isEmpty) {
          if (meta != null) {
            final placeholders = meta is Map ? meta['placeholders'] : null;
            expect(
              placeholders,
              anyOf(isNull, isEmpty),
              reason:
                  'metadata for "$key" declares placeholders not in the value',
            );
          }
        } else {
          expect(
            meta,
            isA<Map<String, dynamic>>(),
            reason:
                'key "$key" has placeholders and must declare @$key metadata',
          );
          final placeholders = (meta as Map)['placeholders'];
          expect(
            placeholders,
            isA<Map<String, dynamic>>(),
            reason: '@$key must declare a placeholders map',
          );
          final declared = (placeholders as Map).cast<String, Object?>();
          expect(
            declared.keys.toSet(),
            zhPlaceholders,
            reason:
                'declared placeholder names for "$key" must match the value',
          );
          for (final entry in declared.entries) {
            expect(
              entry.value,
              isA<Map>(),
              reason: 'placeholder ${entry.key} of "$key" must have metadata',
            );
            final type = (entry.value as Map)['type'];
            expect(
              type,
              isA<String>(),
              reason: 'placeholder ${entry.key} of "$key" must declare a type',
            );
            if (_frozenZh.containsKey(key)) {
              expect(
                type,
                'String',
                reason:
                    'placeholder ${entry.key} of "$key" must be a String for '
                    'the frozen language foundation keys',
              );
            }
          }
        }

        // If the English ARB also carries metadata, it must agree with zh.
        final enMeta = enRaw['@$key'];
        if (enMeta != null) {
          expect(enMeta, isA<Map<String, dynamic>>());
          final enDeclared =
              ((enMeta as Map)['placeholders'] ?? const <String, Object?>{})
                  as Map;
          expect(
            enDeclared.keys.toSet(),
            zhPlaceholders,
            reason: 'en metadata placeholders for "$key" must match zh',
          );
          for (final name in zhPlaceholders) {
            final zhType =
                (((meta as Map)['placeholders'] as Map)[name] as Map)['type'];
            final enType = (enDeclared[name] as Map)['type'];
            expect(enType, zhType);
          }
        }
      }
    },
  );

  test('all message values are non-empty strings', () {
    for (final entry in zh.entries) {
      expect(
        entry.value.trim(),
        isNotEmpty,
        reason: 'zh:${entry.key} is empty',
      );
    }
    for (final entry in en.entries) {
      expect(
        entry.value.trim(),
        isNotEmpty,
        reason: 'en:${entry.key} is empty',
      );
    }
  });

  test('English values have no CJK except the two whitelisted keys', () {
    for (final entry in en.entries) {
      if (_cjkWhitelist.contains(entry.key)) continue;
      expect(
        _cjk.hasMatch(entry.value),
        isFalse,
        reason: 'en:${entry.key} contains CJK: "${entry.value}"',
      );
    }
    // The two intentional Chinese strings are exactly pinned.
    expect(en['settingsLanguageTitle'], '语言 / Language');
    expect(en['settingsLanguageZh'], '简体中文');
    expect(zh['settingsLanguageTitle'], '语言 / Language');
    expect(zh['settingsLanguageZh'], '简体中文');
    expect(en['settingsLanguageEn'], 'English');
    expect(zh['settingsLanguageEn'], 'English');
  });

  test('English values use curly quotes and no straight apostrophe', () {
    for (final entry in en.entries) {
      expect(
        entry.value,
        isNot(contains("'")),
        reason:
            'en:${entry.key} must use curly quotes, not a straight apostrophe',
      );
    }
    expect(
      en['menuUnbindBody4'],
      contains('\u2019'),
      reason: 'the English possessive uses the typographic apostrophe',
    );
  });

  test('English values contain no full-width CJK punctuation', () {
    for (final entry in en.entries) {
      expect(
        _cjkPunctuation.hasMatch(entry.value),
        isFalse,
        reason:
            'en:${entry.key} contains full-width punctuation: "${entry.value}"',
      );
    }
  });

  test('whitespace-sensitive values are preserved byte-for-byte', () {
    for (final entry in _frozenWhitespaceValues.entries) {
      final separator = entry.key.indexOf(':');
      final language = entry.key.substring(0, separator);
      final key = entry.key.substring(separator + 1);
      final values = language == 'zh' ? zh : en;
      expect(
        values[key],
        entry.value,
        reason: '$language:$key whitespace must not be trimmed',
      );
      expect(values[key]!.endsWith(entry.value), isTrue);
    }
    expect(zh['menuBatteryChargingSuffix'], '（充电中）');
    expect(zh['menuRowUnavailableSuffix'], '（当前不可用）');
    expect(zh['menuAxListSeparator'], '，');
  });

  test(
    'every other value has no accidental leading or trailing whitespace',
    () {
      for (final entry in zh.entries) {
        final frozenKey = 'zh:${entry.key}';
        if (_frozenWhitespaceValues.containsKey(frozenKey)) continue;
        expect(
          entry.value,
          entry.value.trim(),
          reason: 'zh:${entry.key} has leading or trailing whitespace',
        );
      }
      for (final entry in en.entries) {
        final frozenKey = 'en:${entry.key}';
        if (_frozenWhitespaceValues.containsKey(frozenKey)) continue;
        expect(
          entry.value,
          entry.value.trim(),
          reason: 'en:${entry.key} has leading or trailing whitespace',
        );
      }
    },
  );

  test('frozen Chinese menu and status copy is unchanged', () {
    for (final entry in _frozenZh.entries) {
      expect(
        zh[entry.key],
        entry.value,
        reason: 'zh:${entry.key} must stay byte-identical to the pre-l10n copy',
      );
    }
  });

  test('generated zh and en classes match the ARB values', () {
    final zhGenerated = _parseGeneratedStrings(
      File('lib/l10n/generated/app_localizations_zh.dart').readAsStringSync(),
    );
    final enGenerated = _parseGeneratedStrings(
      File('lib/l10n/generated/app_localizations_en.dart').readAsStringSync(),
    );
    final enPluralKeys = <String>{
      for (final entry in en.entries)
        if (_icuPluralStart.hasMatch(entry.value)) entry.key,
    };
    expect(
      enPluralKeys,
      isNotEmpty,
      reason: 'positive control: English count messages use ICU plural',
    );
    expect(
      enPluralKeys,
      _pluralEnRenderers.keys.toSet(),
      reason:
          'every English ICU plural message must be evaluated against the '
          'generated class, and every renderer must still be used',
    );

    for (final entry in zh.entries) {
      expect(
        zhGenerated.containsKey(entry.key),
        isTrue,
        reason: 'generated zh file has no accessor for ${entry.key}',
      );
      final placeholders = _placeholdersIn(entry.value);
      expect(
        _toArbTemplate(zhGenerated[entry.key]!, placeholders),
        entry.value,
        reason: 'generated zh value for ${entry.key} differs from app_zh.arb',
      );
    }
    for (final entry in en.entries) {
      if (enPluralKeys.contains(entry.key)) continue;
      expect(
        enGenerated.containsKey(entry.key),
        isTrue,
        reason: 'generated en file has no accessor for ${entry.key}',
      );
      final placeholders = _placeholdersIn(entry.value);
      expect(
        _toArbTemplate(enGenerated[entry.key]!, placeholders),
        entry.value,
        reason: 'generated en value for ${entry.key} differs from app_en.arb',
      );
    }

    final generatedEn = AppLocalizationsEn();
    for (final key in enPluralKeys.toList()..sort()) {
      final tree = _parseIcu(en[key]!);
      final meta = zhRaw['@$key'];
      expect(
        meta,
        isA<Map<String, dynamic>>(),
        reason: 'plural key $key must declare placeholders in app_zh.arb',
      );
      final declared = ((meta as Map)['placeholders'] as Map)
          .cast<String, Object?>();
      final sampleArguments = _sampleArgumentCombinations(
        _placeholdersIn(zh[key]!),
        declared,
        key,
      );
      for (final args in sampleArguments) {
        expect(
          _pluralEnRenderers[key]!(generatedEn, args),
          _renderIcu(tree, args),
          reason:
              'generated en plural for $key differs from app_en.arb for $args',
        );
      }
    }
  });

  test('local engine upgrade keys stay in parity across ARB and generated code', () {
    const expectedZh = <String, String>{
      'settingsAsrLocalTierDefault': '默认（中文 / 中英）',
      'settingsAsrLocalTierFlagship': '旗舰（中文 / 中英）',
      'settingsAsrLocalTierMultilingual': '多语言',
      'settingsAsrLocalModelUpgraded': '当前本地模型不再支持，请改选 Qwen3-ASR-0.6B 或下载受支持模型',
      'settingsAsrLocalFilesLine': '共 {count} 个文件',
      'settingsAsrLocalContextLabel': '热词 / 上下文（可选）',
      'settingsAsrLocalContextHint': '例如：专有名词、人名或领域词',
      'settingsAsrLocalContextHelp': '仅 Qwen3-ASR 模型使用热词与上下文，其他模型会忽略。',
    };
    const expectedEn = <String, String>{
      'settingsAsrLocalTierDefault': 'Default (Chinese / mixed)',
      'settingsAsrLocalTierFlagship': 'Flagship (Chinese / mixed)',
      'settingsAsrLocalTierMultilingual': 'Multilingual',
      'settingsAsrLocalModelUpgraded':
          'The current local model is no longer supported. Choose Qwen3-ASR-0.6B or download a supported model.',
      'settingsAsrLocalFilesLine': '{count} files',
      'settingsAsrLocalContextLabel': 'Hotwords / context (optional)',
      'settingsAsrLocalContextHint':
          'For example: names, products, or domain terms',
      'settingsAsrLocalContextHelp':
          'Used by Qwen3-ASR models only; other models ignore it.',
    };
    expect(expectedZh.keys.toSet(), expectedEn.keys.toSet());
    final zhGenerated = _parseGeneratedStrings(
      File('lib/l10n/generated/app_localizations_zh.dart').readAsStringSync(),
    );
    final enGenerated = _parseGeneratedStrings(
      File('lib/l10n/generated/app_localizations_en.dart').readAsStringSync(),
    );
    for (final key in expectedZh.keys) {
      final zhValue = expectedZh[key]!;
      final enValue = expectedEn[key]!;
      expect(zh[key], zhValue, reason: 'zh:$key');
      expect(en[key], enValue, reason: 'en:$key');
      final placeholders = _placeholdersIn(zhValue);
      expect(
        _placeholdersIn(enValue),
        placeholders,
        reason: 'placeholder parity for $key',
      );
      expect(
        _toArbTemplate(zhGenerated[key]!, placeholders),
        zhValue,
        reason: 'generated zh:$key must match app_zh.arb',
      );
      expect(
        _toArbTemplate(enGenerated[key]!, placeholders),
        enValue,
        reason: 'generated en:$key must match app_en.arb',
      );
      expect(_cjk.hasMatch(enValue), isFalse, reason: 'en:$key CJK');
      expect(enValue.contains("'"), isFalse, reason: 'en:$key straight quote');
      expect(
        _cjkPunctuation.hasMatch(enValue),
        isFalse,
        reason: 'en:$key full-width punctuation',
      );
    }
    final meta = zhRaw['@settingsAsrLocalFilesLine'];
    expect(meta, isA<Map<String, dynamic>>());
    final declared = (((meta as Map)['placeholders']) as Map);
    expect(declared.keys.toSet(), <String>{'count'});
    expect((declared['count'] as Map)['type'], 'int');
    expect(
      zhGenerated['settingsAsrLocalFilesLine'],
      '共 \$count 个文件',
      reason: 'generated accessor interpolates the count placeholder',
    );
    expect(
      enGenerated['settingsAsrLocalFilesLine'],
      '\$count files',
      reason: 'generated accessor interpolates the count placeholder',
    );
  });
}

final RegExp _icuPluralStart = RegExp(r'\{[A-Za-z][A-Za-z0-9]*,\s*plural,');

typedef _PluralEnRenderer =
    String Function(AppLocalizationsEn en, Map<String, Object> arguments);

/// Runtime renderers for every English ICU plural message. Each entry calls
/// the generated English method with the placeholder arguments; the
/// comparison below checks the result against the ARB message for 0, 1 and 2.
final Map<String, _PluralEnRenderer> _pluralEnRenderers =
    <String, _PluralEnRenderer>{
      'batchRenameTitle': (l, a) => l.batchRenameTitle(a['count'] as int),
      'batchTaskDeviceDeleteSucceeded': (l, a) =>
          l.batchTaskDeviceDeleteSucceeded(a['count'] as int),
      'batchTaskLocalDeleteFailed': (l, a) =>
          l.batchTaskLocalDeleteFailed(a['count'] as int),
      'errorAutoTransferFailed': (l, a) =>
          l.errorAutoTransferFailed(a['count'] as int),
      'libraryExportSavedPathsMore': (l, a) => l.libraryExportSavedPathsMore(
        a['savedNames'] as String,
        a['count'] as int,
      ),
      'libraryShareFailedCount': (l, a) =>
          l.libraryShareFailedCount(a['count'] as int),
      'statusAutoTransferDone': (l, a) =>
          l.statusAutoTransferDone(a['count'] as int),
      'statusExportedFiles': (l, a) => l.statusExportedFiles(a['count'] as int),
      'statusExportedFilesDecrypted': (l, a) =>
          l.statusExportedFilesDecrypted(a['count'] as int),
      'statusRecordingCount': (l, a) =>
          l.statusRecordingCount(a['count'] as int),
      'statusRecordingsPageTimeout': (l, a) => l.statusRecordingsPageTimeout(
        a['count'] as int,
        a['page'] as int,
      ),
      'statusSavedCopies': (l, a) => l.statusSavedCopies(
        a['audios'] as int,
        a['transcripts'] as int,
      ),
      'statusSavedCopiesWithFailures': (l, a) =>
          l.statusSavedCopiesWithFailures(
            a['audios'] as int,
            a['failed'] as int,
          ),
      'statusWavCleanupPartialKept': (l, a) => l.statusWavCleanupPartialKept(
        a['deleted'] as int,
        a['kept'] as int,
      ),
      'storageLocalSummary': (l, a) => l.storageLocalSummary(
        a['count'] as int,
        a['size'] as String,
      ),
      'wavCleanupClaimSkips': (l, a) =>
          l.wavCleanupClaimSkips(a['count'] as int),
      'wavCleanupDeleteDialogBody': (l, a) => l.wavCleanupDeleteDialogBody(
        a['count'] as int,
        a['size'] as String,
      ),
      'wavCleanupOtherSkips': (l, a) =>
          l.wavCleanupOtherSkips(a['count'] as int),
      'wavCleanupOutcomePartial': (l, a) => l.wavCleanupOutcomePartial(
        a['deleted'] as int,
        a['size'] as String,
        a['kept'] as int,
      ),
      'wavCleanupOutcomeSuccess': (l, a) => l.wavCleanupOutcomeSuccess(
        a['count'] as int,
        a['size'] as String,
      ),
      'wavCleanupPartialDialogBody': (l, a) => l.wavCleanupPartialDialogBody(
        a['count'] as int,
        a['size'] as String,
      ),
      'wavCleanupPartialFailedCount': (l, a) =>
          l.wavCleanupPartialFailedCount(a['count'] as int),
      'wavCleanupPartialSuccess': (l, a) => l.wavCleanupPartialSuccess(
        a['count'] as int,
        a['size'] as String,
      ),
      'wavCleanupRunHeadlinePartial': (l, a) => l.wavCleanupRunHeadlinePartial(
        a['deleted'] as int,
        a['size'] as String,
        a['kept'] as int,
      ),
      'wavCleanupStalePartialsStats': (l, a) =>
          l.wavCleanupStalePartialsStats(
            a['count'] as int,
            a['size'] as String,
          ),
    };

/// Builds one argument map per combination of sample values. Numeric
/// placeholders take 0, 1 and 2 so both the singular and plural branches are
/// exercised; string placeholders use a tagged literal that survives
/// interpolation unchanged.
List<Map<String, Object>> _sampleArgumentCombinations(
  Set<String> placeholders,
  Map<String, Object?> declared,
  String key,
) {
  final names = placeholders.toList()..sort();
  var combinations = <Map<String, Object>>[<String, Object>{}];
  for (final name in names) {
    final entry = declared[name];
    if (entry is! Map) {
      throw StateError('@$key placeholder $name has no metadata');
    }
    final type = entry['type'];
    final List<Object> values;
    if (type == 'int' || type == 'num') {
      values = const <Object>[0, 1, 2];
    } else if (type == 'String') {
      values = <Object>['<$name>'];
    } else {
      throw StateError('@$key placeholder $name has unsupported type $type');
    }
    combinations = <Map<String, Object>>[
      for (final combination in combinations)
        for (final value in values)
          <String, Object>{...combination, name: value},
    ];
  }
  return combinations;
}

abstract class _IcuNode {
  const _IcuNode();
}

class _IcuText extends _IcuNode {
  const _IcuText(this.value);

  final String value;
}

class _IcuPlaceholder extends _IcuNode {
  const _IcuPlaceholder(this.name);

  final String name;
}

class _IcuPlural extends _IcuNode {
  const _IcuPlural(this.name, this.branches);

  final String name;
  final Map<String, List<_IcuNode>> branches;
}

List<_IcuNode> _parseIcu(String message) {
  final parser = _IcuParser(message);
  final nodes = parser.parseNodes(stopAtBrace: false);
  if (!parser.isAtEnd) {
    throw FormatException('Unexpected trailing ICU input in "$message"');
  }
  return nodes;
}

class _IcuParser {
  _IcuParser(this.source);

  final String source;
  int index = 0;

  bool get isAtEnd => index >= source.length;

  List<_IcuNode> parseNodes({required bool stopAtBrace}) {
    final nodes = <_IcuNode>[];
    final text = StringBuffer();
    void flushText() {
      if (text.isEmpty) return;
      nodes.add(_IcuText(text.toString()));
      text.clear();
    }

    while (index < source.length) {
      final char = source[index];
      if (char == '}') {
        if (!stopAtBrace) {
          throw FormatException('Unexpected } in "$source"');
        }
        flushText();
        return nodes;
      }
      if (char != '{') {
        text.write(char);
        index++;
        continue;
      }
      flushText();
      index++;
      final nameStart = index;
      while (index < source.length && _isIdentifierChar(source[index])) {
        index++;
      }
      final name = source.substring(nameStart, index);
      if (name.isEmpty) {
        throw FormatException('Empty placeholder in "$source"');
      }
      if (index < source.length && source[index] == '}') {
        index++;
        nodes.add(_IcuPlaceholder(name));
        continue;
      }
      if (index >= source.length || source[index] != ',') {
        throw FormatException('Expected , after placeholder $name in "$source"');
      }
      index++;
      _skipWhitespace();
      final keywordStart = index;
      while (index < source.length && _isLetter(source[index])) {
        index++;
      }
      final keyword = source.substring(keywordStart, index);
      if (keyword != 'plural') {
        throw FormatException('Unsupported ICU expression "$keyword"');
      }
      if (index >= source.length || source[index] != ',') {
        throw FormatException('Expected , after plural in "$source"');
      }
      index++;
      final branches = <String, List<_IcuNode>>{};
      while (true) {
        _skipWhitespace();
        if (index >= source.length) {
          throw FormatException('Unterminated plural in "$source"');
        }
        if (source[index] == '}') {
          index++;
          break;
        }
        final selectorStart = index;
        if (source[index] == '=') {
          index++;
          while (index < source.length && _isDigit(source[index])) {
            index++;
          }
        } else {
          while (index < source.length && _isLetter(source[index])) {
            index++;
          }
        }
        final selector = source.substring(selectorStart, index);
        if (selector.isEmpty) {
          throw FormatException('Empty plural selector in "$source"');
        }
        _skipWhitespace();
        if (index >= source.length || source[index] != '{') {
          throw FormatException('Expected { for plural case $selector');
        }
        index++;
        final branch = parseNodes(stopAtBrace: true);
        if (index >= source.length || source[index] != '}') {
          throw FormatException('Unterminated plural case $selector');
        }
        index++;
        if (branches.containsKey(selector)) {
          throw FormatException('Duplicate plural case $selector');
        }
        branches[selector] = branch;
      }
      nodes.add(_IcuPlural(name, branches));
    }
    if (stopAtBrace) {
      throw FormatException('Unterminated ICU branch in "$source"');
    }
    flushText();
    return nodes;
  }

  void _skipWhitespace() {
    while (index < source.length && source[index].trim().isEmpty) {
      index++;
    }
  }

  static bool _isIdentifierChar(String char) {
    final unit = char.codeUnitAt(0);
    return (unit >= 0x30 && unit <= 0x39) ||
        (unit >= 0x41 && unit <= 0x5A) ||
        (unit >= 0x61 && unit <= 0x7A) ||
        char == '_';
  }

  static bool _isLetter(String char) {
    final unit = char.codeUnitAt(0);
    return (unit >= 0x41 && unit <= 0x5A) ||
        (unit >= 0x61 && unit <= 0x7A);
  }

  static bool _isDigit(String char) {
    final unit = char.codeUnitAt(0);
    return unit >= 0x30 && unit <= 0x39;
  }
}

String _renderIcu(List<_IcuNode> nodes, Map<String, Object> arguments) {
  final output = StringBuffer();
  for (final node in nodes) {
    if (node is _IcuText) {
      output.write(node.value);
    } else if (node is _IcuPlaceholder) {
      final value = arguments[node.name];
      if (value == null) {
        throw StateError('Missing ICU argument ${node.name}');
      }
      output.write('$value');
    } else if (node is _IcuPlural) {
      final value = arguments[node.name];
      if (value is! int) {
        throw StateError('ICU plural ${node.name} needs an int argument');
      }
      final exact = node.branches['=$value'];
      if (exact != null) {
        output.write(_renderIcu(exact, arguments));
        continue;
      }
      List<_IcuNode>? branch;
      if (value == 1) {
        branch = node.branches['one'] ?? node.branches['other'];
      } else if (value == 2) {
        branch = node.branches['two'] ?? node.branches['other'];
      } else {
        branch = node.branches['other'];
      }
      if (branch == null) {
        throw StateError('ICU plural ${node.name} has no usable branch');
      }
      output.write(_renderIcu(branch, arguments));
    } else {
      throw StateError('Unknown ICU node ${node.runtimeType}');
    }
  }
  return output.toString();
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

Map<String, String> _values(Map<String, dynamic> arb) {
  final result = <String, String>{};
  for (final entry in arb.entries) {
    if (entry.key.startsWith('@')) continue;
    expect(
      entry.value,
      isA<String>(),
      reason: 'ARB value for ${entry.key} must be a string',
    );
    result[entry.key] = entry.value as String;
  }
  return result;
}

Set<String> _placeholdersIn(String value) => <String>{
  for (final match in _placeholder.allMatches(value)) match.group(1)!,
};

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

String _toArbTemplate(String rawLiteral, Iterable<String> placeholders) {
  var text = _decodeDartLiteral(rawLiteral);
  for (final name in placeholders) {
    final escaped = RegExp.escape(name);
    text = text.replaceAll(RegExp(r'\$\{' + escaped + r'\}'), '{$name}');
    text = text.replaceAll(
      RegExp(r'\$' + escaped + r'(?![A-Za-z0-9_])'),
      '{$name}',
    );
  }
  return text;
}

String _decodeDartLiteral(String raw) {
  final out = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    if (ch != r'\') {
      out.write(ch);
      continue;
    }
    if (i + 1 >= raw.length) {
      out.write(ch);
      break;
    }
    i++;
    final next = raw[i];
    switch (next) {
      case '\\':
        out.write('\\');
        break;
      case "'":
        out.write("'");
        break;
      case '"':
        out.write('"');
        break;
      case r'$':
        out.write(r'$');
        break;
      case 'n':
        out.write('\n');
        break;
      case 'r':
        out.write('\r');
        break;
      case 't':
        out.write('\t');
        break;
      default:
        out.write(next);
        break;
    }
  }
  return out.toString();
}
