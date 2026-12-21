// Localized firmware-advice helpers and punctuation-agnostic clause joining.
//
// Firmware copy lives in the ARB catalog and resolves through the `l10n`
// parameter (or the runtime locale), so these tests pin the locale-agnostic
// behavior that English callers rely on: leading separators in either
// punctuation style, ASCII and CJK sentence endings, and the `l10n`
// parameter accepted by every public entry point.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/firmware_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

void main() {
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  group('failureAdvice', () {
    test('strips the leading Chinese separator from a suspected clause', () {
      expect(
        FirmwareCompat.failureAdvice('03.66'),
        '固件 03.66 可能需绑定密钥认证',
      );
      expect(
        FirmwareCompat.failureAdvice('03.66', l10n: zh),
        '固件 03.66 可能需绑定密钥认证',
      );
      expect(
        FirmwareCompat.failureAdvice('03.66', l10n: en),
        'Firmware 03.66 may need binding-key auth',
      );
    });

    test('unknown versions honor unknownClause', () {
      expect(
        FirmwareCompat.failureAdvice(''),
        '设备固件版本未能识别',
      );
      expect(
        FirmwareCompat.failureAdvice('', unknownClause: false),
        isNull,
      );
    });

    test('verified and older firmware have no advice', () {
      expect(FirmwareCompat.failureAdvice('04.92'), isNull);
      expect(FirmwareCompat.failureAdvice('03.55'), isNull);
    });
  });

  group('errorCarriesFailureAdvice', () {
    test('a null or empty error never carries advice', () {
      expect(FirmwareCompat.errorCarriesFailureAdvice(null, '03.66'), isFalse);
      expect(FirmwareCompat.errorCarriesFailureAdvice('', '03.66'), isFalse);
    });

    test('matches the appended clause in both separator styles', () {
      const advice = '固件 03.66 可能需绑定密钥认证';
      for (final clause in <String>['；$advice', '; $advice', ';$advice']) {
        final error = '绑定失败，请重新连接后重试$clause';
        expect(
          FirmwareCompat.errorCarriesFailureAdvice(error, '03.66'),
          isTrue,
          reason: error,
        );
      }
      const enAdvice = 'Firmware 03.66 may need binding-key auth';
      for (final clause in <String>['; $enAdvice', ';$enAdvice', '；$enAdvice']) {
        final error = 'Binding failed; please reconnect and retry$clause';
        expect(
          FirmwareCompat.errorCarriesFailureAdvice(error, '03.66', l10n: en),
          isTrue,
          reason: error,
        );
      }
    });

    test('matches a raw advice sentence without its separator', () {
      expect(
        FirmwareCompat.errorCarriesFailureAdvice(
          '固件 03.66 可能需绑定密钥认证',
          '03.66',
        ),
        isTrue,
      );
      expect(
        FirmwareCompat.errorCarriesFailureAdvice(
          'Firmware 03.66 may need binding-key auth',
          '03.66',
          l10n: en,
        ),
        isTrue,
      );
    });

    test('an unrelated failure does not match', () {
      expect(
        FirmwareCompat.errorCarriesFailureAdvice('设备离线', '03.66'),
        isFalse,
      );
      expect(
        FirmwareCompat.errorCarriesFailureAdvice(
          'Firmware 04.93 is newer than the verified baseline',
          '03.66',
          l10n: en,
        ),
        isFalse,
        reason: 'only the matching firmware clause counts',
      );
    });

    test('unknown version advice respects unknownClause', () {
      expect(
        FirmwareCompat.errorCarriesFailureAdvice(
          '连接失败；设备固件版本未能识别',
          '',
        ),
        isTrue,
      );
      expect(
        FirmwareCompat.errorCarriesFailureAdvice(
          '连接失败；设备固件版本未能识别',
          '',
          unknownClause: false,
        ),
        isFalse,
      );
      expect(
        FirmwareCompat.errorCarriesFailureAdvice('连接失败', ''),
        isFalse,
      );
    });
  });

  group('appendClause punctuation', () {
    test('ASCII sentence endings join with one space', () {
      const advice = '固件 03.66 可能需绑定密钥认证';
      for (final base in <String>[
        'Bind failed.',
        'Bind failed!',
        'Bind failed?',
      ]) {
        final merged = FirmwareCompat.appendClause(base, '; $advice');
        expect(
          merged,
          '$base $advice',
          reason: 'ASCII sentence punctuation must not be doubled',
        );
        expect(merged, isNot(contains('.;')));
        expect(merged, isNot(contains('。；')));
      }
      expect(
        FirmwareCompat.appendClause(
          'Bind failed.',
          en.firmwareClauseBindingKey('03.66'),
          l10n: en,
        ),
        'Bind failed. Firmware 03.66 may need binding-key auth',
      );
    });

    test('an ASCII message keeps its existing trailing whitespace', () {
      const advice = '固件 03.66 可能需绑定密钥认证';
      expect(
        FirmwareCompat.appendClause('Bind failed. ', '; $advice'),
        'Bind failed. $advice',
      );
    });

    test('ASCII plain failure keeps the clause separator without extra space',
        () {
      expect(
        FirmwareCompat.appendClause(
          'Bind failed',
          '; 固件 03.66 可能需绑定密钥认证',
        ),
        'Bind failed; 固件 03.66 可能需绑定密钥认证',
      );
    });

    test('CJK sentence endings still join without a space', () {
      const advice = '固件 03.66 可能需绑定密钥认证';
      for (final end in <String>['。', '！', '？']) {
        expect(
          FirmwareCompat.appendClause('设备离线$end', '；$advice'),
          '设备离线$end$advice',
          reason: end,
        );
      }
      expect(
        FirmwareCompat.appendClause('设备离线。', '; $advice', l10n: zh),
        '设备离线。$advice',
        reason: 'the separator style of the clause does not change the join',
      );
    });

    test('separator stripping is locale-agnostic and trimmed', () {
      expect(
        FirmwareCompat.appendClause('完成。', '；  固件提示'),
        '完成。固件提示',
      );
      expect(
        FirmwareCompat.appendClause('Done.', ';   Firmware hint'),
        'Done. Firmware hint',
      );
      expect(
        FirmwareCompat.appendClause('Plain', '；提示'),
        'Plain；提示',
      );
    });

    test('empty inputs stay neutral', () {
      expect(FirmwareCompat.appendClause('x', null), 'x');
      expect(FirmwareCompat.appendClause('x', ''), 'x');
      expect(FirmwareCompat.appendClause('x', '；'), 'x');
      expect(FirmwareCompat.appendClause('', '；固件提示'), '固件提示');
      expect(FirmwareCompat.appendClause('', '; firmware hint'), 'firmware hint');
    });
  });

  test('localized API accepts zh and en catalogs on every entry point', () {
    for (final l in <AppLocalizations>[zh, en]) {
      expect(FirmwareCompat.passiveNotice('03.66', l10n: l), isNotNull);
      expect(FirmwareCompat.passiveNotice('04.92', l10n: l), isNull);
      expect(FirmwareCompat.shortNotice('03.66', l10n: l), isNotNull);
      expect(FirmwareCompat.shortNotice('04.92', l10n: l), isNull);
      expect(FirmwareCompat.failureClause('03.66', l10n: l), isNotNull);
      expect(FirmwareCompat.failureClause('04.92', l10n: l), isNull);
      expect(FirmwareCompat.failureAdvice('03.66', l10n: l), isNotNull);
      expect(
        FirmwareCompat.errorCarriesFailureAdvice(
          FirmwareCompat.appendClause(
            'Bind failed.',
            FirmwareCompat.failureClause('03.66', l10n: l),
            l10n: l,
          ),
          '03.66',
          l10n: l,
        ),
        isTrue,
      );
    }
  });
}
