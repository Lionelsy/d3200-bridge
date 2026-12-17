// Firmware compatibility tiers and user-facing copy for the D3200
// (soundcore Work).
//
// Only one firmware has been verified end to end in this repository: 04.92
// (see DeviceCommands.stopRecord). The README documents that 03.56+ firmware
// adds a binding-key authentication step this app does not implement, so a
// 03.56+ unit may refuse bind/unbind or the device-side recording list. That
// threshold is a hypothesis, not a captured fact: every sentence here says
// 「可能」 and never claims the device rejected anything.

/// Coarse compatibility tier for a device-reported firmware string.
enum FirmwareTier {
  /// The firmware this repository verified end to end.
  verified,

  /// Numerically newer than [FirmwareCompat.verifiedBaseline]; untested.
  newerThanVerified,

  /// 03.56+ on the 03.x line: may require the 0B/8B binding-key auth.
  bindingKeyAuthSuspected,

  /// Well-formed but older / unrelated.
  other,

  /// Missing, or not shaped like `dd.dd`.
  unknown,
}

/// Pure classifier and copy for firmware compatibility.
///
/// Length budgets (the menu bar renders `errorMessage` in two lines at 300 pt,
/// `MenuBarPopover.swift` errorRow): [passiveNotice] <= 64 runes,
/// [shortNotice] <= 20 runes, [failureClause] <= 24 runes so that
/// `base + clause` stays <= 44 runes.
abstract final class FirmwareCompat {
  /// The firmware this repository verified end to end (2026-11-16).
  static const String verifiedBaseline = '04.92';

  static final RegExp _shape = RegExp(r'^(\d{2})\.(\d{2})$');

  static (int, int)? _majorMinor(String raw) {
    final match = _shape.firstMatch(raw.trim());
    if (match == null) return null;
    return (int.parse(match.group(1)!), int.parse(match.group(2)!));
  }

  /// Tier for [raw]; only the 5-character `dd.dd` shape is understood.
  ///
  /// `''`, `'1.0.0'`, `'4.9X'` and `'V1.02'` stay [FirmwareTier.unknown]
  /// instead of being guessed at.
  static FirmwareTier tierFor(String raw) {
    final version = _majorMinor(raw);
    if (version == null) return FirmwareTier.unknown;
    final (major, minor) = version;
    if (major == 4 && minor == 92) return FirmwareTier.verified;
    if (major == 3 && minor >= 56) {
      return FirmwareTier.bindingKeyAuthSuspected;
    }
    if (major > 4 || (major == 4 && minor > 92)) {
      return FirmwareTier.newerThanVerified;
    }
    return FirmwareTier.other;
  }

  /// Long passive explanation for the Device tab; null when there is nothing
  /// to explain (verified / older / unknown).
  static String? passiveNotice(String raw) {
    final version = raw.trim();
    return switch (tierFor(raw)) {
      FirmwareTier.bindingKeyAuthSuspected =>
        '当前固件 $version 可能需要绑定密钥认证（0B/8B），本版本未实现；'
            '绑定、解绑与设备端录音列表可能被设备拒绝。',
      FirmwareTier.newerThanVerified =>
        '当前固件 $version 高于本版本验证过的 $verifiedBaseline，兼容性未验证；'
            '若连接或录音列表失败，可能与固件版本有关。',
      FirmwareTier.verified ||
      FirmwareTier.other ||
      FirmwareTier.unknown => null,
    };
  }

  /// One-line hint for the onboarding success step (banner capped at two
  /// lines); null for every tier without advice.
  static String? shortNotice(String raw) {
    final version = raw.trim();
    return switch (tierFor(raw)) {
      FirmwareTier.bindingKeyAuthSuspected => '固件 $version 可能需绑定密钥认证',
      FirmwareTier.newerThanVerified => '固件 $version 高于已验证版本',
      FirmwareTier.verified ||
      FirmwareTier.other ||
      FirmwareTier.unknown => null,
    };
  }

  /// Clause appended to a failure message.
  ///
  /// [unknownClause] adds 「；设备固件版本未能识别」 when the device never
  /// reported a usable version. Connect/handshake failures pass `false` so a
  /// first-time link never invents a version.
  static String? failureClause(String raw, {bool unknownClause = true}) {
    final version = raw.trim();
    return switch (tierFor(raw)) {
      FirmwareTier.bindingKeyAuthSuspected => '；固件 $version 可能需绑定密钥认证',
      FirmwareTier.newerThanVerified => '；固件 $version 高于已验证版本',
      FirmwareTier.unknown => unknownClause ? '；设备固件版本未能识别' : null,
      FirmwareTier.verified || FirmwareTier.other => null,
    };
  }

  /// Joins [clause] to [message] without doubling sentence punctuation.
  ///
  /// A message that already ended its sentence (。！？) takes the clause as the
  /// next sentence; otherwise the clause keeps its own leading 「；」.
  static String appendClause(String message, String? clause) {
    if (clause == null || clause.isEmpty) return message;
    final rest = clause.startsWith('；') ? clause.substring(1) : clause;
    if (message.isEmpty) return rest;
    const sentenceEnds = ['。', '！', '？'];
    if (sentenceEnds.any(message.endsWith)) return '$message$rest';
    return '$message$clause';
  }
}
