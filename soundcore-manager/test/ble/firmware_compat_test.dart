// Firmware compatibility tiers and user-facing copy for the D3200.
//
// Pure Dart: the classifier reads only the device-reported firmware string and
// every sentence is pinned with its rune budget. `04.92` is the single version
// this repository verified end to end (DeviceCommands.stopRecord); `03.56+` is
// the documented-but-unimplemented binding-key line and is described as
// possible, never as a captured refusal. No device, socket or widget involved.

import 'package:anker_recorder/protocol/firmware_compat.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('tierFor', () {
    test('the verified baseline is an exact match after trimming', () {
      expect(FirmwareCompat.tierFor('04.92'), FirmwareTier.verified);
      expect(FirmwareCompat.tierFor(' 04.92 '), FirmwareTier.verified);
    });

    test('the 03.56+ line is the suspected binding-key firmware', () {
      for (final raw in const ['03.56', '03.66', '03.99']) {
        expect(
          FirmwareCompat.tierFor(raw),
          FirmwareTier.bindingKeyAuthSuspected,
          reason: raw,
        );
      }
    });

    test('anything numerically newer than 04.92 is unverified', () {
      for (final raw in const ['04.93', '05.00', '99.99']) {
        expect(
          FirmwareCompat.tierFor(raw),
          FirmwareTier.newerThanVerified,
          reason: raw,
        );
      }
    });

    test('well-formed but older or unrelated versions stay other', () {
      for (final raw in const ['03.55', '02.10', '04.50']) {
        expect(FirmwareCompat.tierFor(raw), FirmwareTier.other, reason: raw);
      }
    });

    test('the shape gate never guesses at a malformed version', () {
      for (final raw in const ['', '1.0.0', '4.9X', 'V1.02', '03.6', '004.92']) {
        expect(
          FirmwareCompat.tierFor(raw),
          FirmwareTier.unknown,
          reason: '"$raw" is not a 5-character dd.dd string',
        );
      }
    });
  });

  group('passiveNotice', () {
    test('03.66 explains the unimplemented 0B/8B gate', () {
      const expected =
          '当前固件 03.66 可能需要绑定密钥认证（0B/8B），本版本未实现；'
          '绑定、解绑与设备端录音列表可能被设备拒绝。';
      expect(FirmwareCompat.passiveNotice('03.66'), expected);
      expect(expected.runes.length, lessThanOrEqualTo(64));
      expect(expected, contains('0B/8B'));
      expect(expected, contains('未实现'));
    });

    test('04.93 explains it is newer than the verified baseline', () {
      const expected =
          '当前固件 04.93 高于本版本验证过的 04.92，兼容性未验证；'
          '若连接或录音列表失败，可能与固件版本有关。';
      expect(FirmwareCompat.passiveNotice('04.93'), expected);
      expect(expected.runes.length, lessThanOrEqualTo(64));
      expect(expected, contains('高于本版本验证过的 04.92'));
    });

    test('verified, older and unknown versions have nothing to explain', () {
      for (final raw in const ['04.92', '03.55', '1.0.0', '']) {
        expect(FirmwareCompat.passiveNotice(raw), isNull, reason: '"$raw"');
      }
    });
  });

  group('shortNotice', () {
    test('the onboarding hint fits one short line per tier', () {
      const suspected = '固件 03.66 可能需绑定密钥认证';
      const newer = '固件 04.93 高于已验证版本';
      expect(FirmwareCompat.shortNotice('03.66'), suspected);
      expect(FirmwareCompat.shortNotice('04.93'), newer);
      expect(suspected.runes.length, lessThanOrEqualTo(20));
      expect(newer.runes.length, lessThanOrEqualTo(20));
    });

    test('the verified baseline has no onboarding hint', () {
      expect(FirmwareCompat.shortNotice('04.92'), isNull);
    });
  });

  group('failureClause', () {
    test('suspected and newer versions append a bounded clause', () {
      const suspected = '；固件 03.66 可能需绑定密钥认证';
      const newer = '；固件 04.93 高于已验证版本';
      expect(FirmwareCompat.failureClause('03.66'), suspected);
      expect(FirmwareCompat.failureClause('04.93'), newer);
      expect(suspected.runes.length, lessThanOrEqualTo(24));
      expect(newer.runes.length, lessThanOrEqualTo(24));
    });

    test('verified and older versions add no clause', () {
      expect(FirmwareCompat.failureClause('03.55'), isNull);
      expect(FirmwareCompat.failureClause('04.92'), isNull);
    });

    test('an unknown version is named only when the caller allows it', () {
      expect(FirmwareCompat.failureClause(''), '；设备固件版本未能识别');
      expect(
        FirmwareCompat.failureClause('', unknownClause: false),
        isNull,
        reason: 'a first-time link must not invent a version',
      );
    });
  });

  group('appendClause', () {
    test('a plain failure keeps the clause semicolon', () {
      const merged = '绑定失败，请重新连接后重试；固件 03.66 可能需绑定密钥认证';
      expect(
        FirmwareCompat.appendClause(
          '绑定失败，请重新连接后重试',
          '；固件 03.66 可能需绑定密钥认证',
        ),
        merged,
      );
      expect(merged.runes.length, lessThanOrEqualTo(44));
    });

    test('an already-finished sentence never doubles the punctuation', () {
      // bleErrorText may hand back a domain sentence that ends with 。
      const merged = '设备离线。请重试或重新连接设备。固件 03.66 可能需绑定密钥认证';
      expect(
        FirmwareCompat.appendClause(
          '设备离线。请重试或重新连接设备。',
          '；固件 03.66 可能需绑定密钥认证',
        ),
        merged,
      );
      expect(merged, isNot(contains('。；')));
      expect(merged.runes.length, lessThanOrEqualTo(44));
    });

    test('a null clause and an empty message are neutral', () {
      expect(FirmwareCompat.appendClause('x', null), 'x');
      expect(
        FirmwareCompat.appendClause('', '；固件 03.66 可能需绑定密钥认证'),
        '固件 03.66 可能需绑定密钥认证',
      );
    });
  });

  test('every failure message stays inside the 44-rune menu bar budget', () {
    // The menu bar renders `errorMessage` in two lines at 300 pt; the base
    // sentences are the ones the 0x0B branches and the connect path produce.
    const bases = [
      '绑定结果未确认，请重新连接后确认绑定状态',
      '解绑结果未确认，请重新连接后确认设备状态',
      '绑定确认结果未确认，请重新连接后确认绑定状态',
      '绑定失败，请重新连接后重试',
      '解绑失败，请重新连接后重试',
      '设备通信中断，请重新连接',
    ];
    final clauses = [
      FirmwareCompat.failureClause('03.66'),
      FirmwareCompat.failureClause('04.93'),
      FirmwareCompat.failureClause(''),
      FirmwareCompat.failureClause('', unknownClause: false),
    ];
    for (final base in bases) {
      for (final clause in clauses) {
        final merged = FirmwareCompat.appendClause(base, clause);
        expect(
          merged.runes.length,
          lessThanOrEqualTo(44),
          reason: '"$base" + $clause',
        );
        expect(merged, startsWith(base));
      }
    }
  });
}
