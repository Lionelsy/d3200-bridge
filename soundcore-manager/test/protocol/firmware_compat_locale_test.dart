// Firmware compatibility copy: zh keeps the legacy bytes and budgets, en uses
// the generated catalog with locale-agnostic joining and advice matching.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/firmware_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');
final _fullWidth = RegExp(r'[\u3000-\u303f\uff00-\uffef]');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('tiers and baseline are unchanged', () {
    expect(FirmwareCompat.verifiedBaseline, '04.92');
    expect(FirmwareCompat.tierFor('04.92'), FirmwareTier.verified);
    expect(
      FirmwareCompat.tierFor('03.66'),
      FirmwareTier.bindingKeyAuthSuspected,
    );
    expect(FirmwareCompat.tierFor('03.55'), FirmwareTier.other);
    expect(FirmwareCompat.tierFor('04.93'), FirmwareTier.newerThanVerified);
    expect(FirmwareCompat.tierFor(''), FirmwareTier.unknown);
    expect(FirmwareCompat.tierFor('V1.02'), FirmwareTier.unknown);
  });

  test('zh notices, clauses and advice keep legacy bytes and budgets', () {
    final passiveBinding = FirmwareCompat.passiveNotice('03.66');
    final passiveNewer = FirmwareCompat.passiveNotice('04.93');
    expect(
      passiveBinding,
      '当前固件 03.66 可能需要绑定密钥认证（0B/8B），本版本未实现；'
      '绑定、解绑与设备端录音列表可能被设备拒绝。',
    );
    expect(passiveBinding, zh.firmwarePassiveBindingKey('03.66'));
    expect(passiveNewer, zh.firmwarePassiveNewer('04.93', '04.92'));
    expect(passiveBinding!.runes.length, lessThanOrEqualTo(64));
    expect(passiveNewer!.runes.length, lessThanOrEqualTo(64));
    expect(FirmwareCompat.passiveNotice('04.92'), isNull);

    expect(
      FirmwareCompat.shortNotice('03.66'),
      '固件 03.66 可能需绑定密钥认证',
    );
    expect(
      FirmwareCompat.shortNotice('04.93'),
      zh.firmwareShortNewer('04.93'),
    );
    expect(FirmwareCompat.shortNotice('04.92'), isNull);

    expect(
      FirmwareCompat.failureClause('03.66'),
      '；固件 03.66 可能需绑定密钥认证',
    );
    expect(
      FirmwareCompat.failureClause('04.93'),
      zh.firmwareClauseNewer('04.93'),
    );
    expect(FirmwareCompat.failureClause(''), '；设备固件版本未能识别');
    expect(
      FirmwareCompat.failureClause('', unknownClause: false),
      isNull,
    );
    expect(FirmwareCompat.failureClause('04.92'), isNull);
    expect(
      FirmwareCompat.failureClause('03.66')!.runes.length,
      lessThanOrEqualTo(24),
    );
    expect(
      FirmwareCompat.failureAdvice('03.66'),
      '固件 03.66 可能需绑定密钥认证',
    );
    expect(FirmwareCompat.failureAdvice(''), '设备固件版本未能识别');
  });

  test('en notices, clauses and advice use generated copy without CJK', () {
    AppL10n.apply(const Locale('en'));
    final binding = FirmwareCompat.passiveNotice('03.66');
    final newer = FirmwareCompat.passiveNotice('04.93');
    expect(binding, en.firmwarePassiveBindingKey('03.66'));
    expect(newer, en.firmwarePassiveNewer('04.93', '04.92'));
    expect(FirmwareCompat.passiveNotice('04.92'), isNull);
    expect(FirmwareCompat.shortNotice('03.66'), en.firmwareShortBindingKey('03.66'));
    expect(FirmwareCompat.shortNotice('04.93'), en.firmwareShortNewer('04.93'));
    expect(FirmwareCompat.failureClause('03.66'), en.firmwareClauseBindingKey('03.66'));
    expect(FirmwareCompat.failureClause('04.93'), en.firmwareClauseNewer('04.93'));
    expect(FirmwareCompat.failureClause(''), en.firmwareClauseUnknown);
    expect(FirmwareCompat.failureAdvice('03.66'), 'Firmware 03.66 may need binding-key auth');
    expect(FirmwareCompat.failureAdvice(''), 'Device firmware version unknown');

    for (final value in <String>[
      binding!,
      newer!,
      FirmwareCompat.shortNotice('03.66')!,
      FirmwareCompat.failureClause('03.66')!,
      FirmwareCompat.failureClause('')!,
    ]) {
      expect(_cjk.hasMatch(value), isFalse, reason: value);
      expect(_fullWidth.hasMatch(value), isFalse, reason: value);
    }
    expect(
      FirmwareCompat.failureClause('03.66'),
      isNot('；固件 03.66 可能需绑定密钥认证'),
    );
  });

  test('explicit l10n overrides the runtime locale', () {
    expect(
      FirmwareCompat.passiveNotice('03.66', l10n: en),
      en.firmwarePassiveBindingKey('03.66'),
    );
    AppL10n.apply(const Locale('en'));
    expect(
      FirmwareCompat.passiveNotice('03.66', l10n: zh),
      zh.firmwarePassiveBindingKey('03.66'),
    );
    expect(
      FirmwareCompat.shortNotice('03.66'),
      en.firmwareShortBindingKey('03.66'),
    );
  });

  test('joining strips ASCII and CJK separators and spaces sentences', () {
    const message = 'Bind failed.';
    expect(
      FirmwareCompat.appendClause(message, '; Firmware hint', l10n: en),
      'Bind failed. Firmware hint',
    );
    expect(
      FirmwareCompat.appendClause('Bind failed', '; Firmware hint', l10n: en),
      'Bind failed; Firmware hint',
    );
    expect(
      FirmwareCompat.appendClause('完成。', '；固件提示', l10n: zh),
      '完成。固件提示',
    );
    expect(FirmwareCompat.appendClause('Bind failed.', null), 'Bind failed.');
    expect(FirmwareCompat.appendClause('x', ';'), 'x');

    final enFailure = FirmwareCompat.appendClause(
      'Bind failed.',
      FirmwareCompat.failureClause('03.66', l10n: en),
      l10n: en,
    );
    expect(enFailure, 'Bind failed. Firmware 03.66 may need binding-key auth');
    expect(
      FirmwareCompat.errorCarriesFailureAdvice(enFailure, '03.66', l10n: en),
      isTrue,
    );
    expect(
      FirmwareCompat.errorCarriesFailureAdvice(enFailure, '04.93', l10n: en),
      isFalse,
    );

    final zhFailure = FirmwareCompat.appendClause(
      '绑定失败。',
      FirmwareCompat.failureClause('03.66', l10n: zh),
      l10n: zh,
    );
    expect(zhFailure, '绑定失败。固件 03.66 可能需绑定密钥认证');
    expect(
      FirmwareCompat.errorCarriesFailureAdvice(zhFailure, '03.66', l10n: zh),
      isTrue,
    );
  });

  test('unknown-version advice matching respects unknownClause in both locales',
      () {
    expect(
      FirmwareCompat.errorCarriesFailureAdvice(
        'Connect failed; Device firmware version unknown',
        '',
        l10n: en,
      ),
      isTrue,
    );
    expect(
      FirmwareCompat.errorCarriesFailureAdvice(
        'Connect failed; Device firmware version unknown',
        '',
        unknownClause: false,
        l10n: en,
      ),
      isFalse,
    );
    expect(
      FirmwareCompat.errorCarriesFailureAdvice(
        '连接失败；设备固件版本未能识别',
        '',
        l10n: zh,
      ),
      isTrue,
    );
    expect(
      FirmwareCompat.errorCarriesFailureAdvice(null, '03.66', l10n: en),
      isFalse,
    );
  });
}
