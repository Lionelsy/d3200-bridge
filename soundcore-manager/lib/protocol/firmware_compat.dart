// Firmware compatibility tiers and user-facing copy for the D3200
// (soundcore Work).
//
// Only one firmware has been verified end to end in this repository: 04.92
// (see DeviceCommands.stopRecord). The README documents that 03.56+ firmware
// adds a binding-key authentication step this app does not implement, so a
// 03.56+ unit may refuse bind/unbind or the device-side recording list. That
// threshold is a hypothesis, not a captured fact: every sentence here says
// 「可能」 and never claims the device rejected anything.

import '../l10n/app_l10n.dart';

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
  ///
  /// [l10n] is the locale the caller renders in; defaults to the runtime
  /// locale.
  static String? passiveNotice(String raw, {AppLocalizations? l10n}) {
    final version = raw.trim();
    final l = l10n ?? AppL10n.current;
    return switch (tierFor(raw)) {
      FirmwareTier.bindingKeyAuthSuspected => l.firmwarePassiveBindingKey(
        version,
      ),
      FirmwareTier.newerThanVerified => l.firmwarePassiveNewer(
        version,
        verifiedBaseline,
      ),
      FirmwareTier.verified ||
      FirmwareTier.other ||
      FirmwareTier.unknown => null,
    };
  }

  /// One-line hint for the onboarding success step (banner capped at two
  /// lines); null for every tier without advice.
  static String? shortNotice(String raw, {AppLocalizations? l10n}) {
    final version = raw.trim();
    final l = l10n ?? AppL10n.current;
    return switch (tierFor(raw)) {
      FirmwareTier.bindingKeyAuthSuspected => l.firmwareShortBindingKey(
        version,
      ),
      FirmwareTier.newerThanVerified => l.firmwareShortNewer(version),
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
  static String? failureClause(
    String raw, {
    bool unknownClause = true,
    AppLocalizations? l10n,
  }) {
    final version = raw.trim();
    final l = l10n ?? AppL10n.current;
    return switch (tierFor(raw)) {
      FirmwareTier.bindingKeyAuthSuspected => l.firmwareClauseBindingKey(
        version,
      ),
      FirmwareTier.newerThanVerified => l.firmwareClauseNewer(version),
      FirmwareTier.unknown => unknownClause ? l.firmwareClauseUnknown : null,
      FirmwareTier.verified || FirmwareTier.other => null,
    };
  }

  /// [failureClause] without its leading separator, for matching against an
  /// existing error message.
  ///
  /// Both CJK and ASCII separators (「；」 / `;`) and surrounding whitespace are
  /// stripped so the advice does not depend on one locale's punctuation.
  static String? failureAdvice(
    String raw, {
    bool unknownClause = true,
    AppLocalizations? l10n,
  }) {
    final clause = failureClause(
      raw,
      unknownClause: unknownClause,
      l10n: l10n,
    );
    if (clause == null) return null;
    final advice = _stripLeadingSeparator(clause);
    return advice.isEmpty ? null : advice;
  }

  /// True when [error] already carries the same firmware advice the passive
  /// notice or onboarding hint would show.
  ///
  /// A failure message gets the advice appended once; the separate notice or
  /// hint must not repeat that sentence. Only the matching firmware clause
  /// counts: an unrelated failure keeps the notice.
  static bool errorCarriesFailureAdvice(
    String? error,
    String raw, {
    bool unknownClause = true,
    AppLocalizations? l10n,
  }) {
    if (error == null || error.isEmpty) return false;
    final advice = failureAdvice(
      raw,
      unknownClause: unknownClause,
      l10n: l10n,
    );
    if (advice == null) return false;
    return error.contains(advice);
  }

  static String _stripLeadingSeparator(String clause) {
    var rest = clause.trimLeft();
    if (rest.startsWith('；') || rest.startsWith(';')) {
      rest = rest.substring(1);
    }
    return rest.trimLeft();
  }

  /// Joins [clause] to [message] without doubling sentence punctuation.
  ///
  /// A message that already ended its sentence takes the clause as the next
  /// sentence: CJK endings ([。！？]) join directly, ASCII endings ([.!?]) join
  /// with a single space. Otherwise the clause keeps its own leading separator
  /// (「；」 or `;`). The rule is locale-agnostic so English copy never needs a
  /// Chinese separator just to be joined.
  static String appendClause(
    String message,
    String? clause, {
    AppLocalizations? l10n,
  }) {
    if (clause == null || clause.isEmpty) return message;
    final rest = _stripLeadingSeparator(clause);
    if (message.isEmpty) return rest;
    if (rest.isEmpty) return message;
    final trimmed = message.trimRight();
    if (trimmed.isEmpty) return message;
    const cjkSentenceEnds = ['。', '！', '？'];
    if (cjkSentenceEnds.any(trimmed.endsWith)) return '$message$rest';
    const asciiSentenceEnds = ['.', '!', '?'];
    if (asciiSentenceEnds.any(trimmed.endsWith)) {
      final gap = trimmed.length < message.length ? '' : ' ';
      return '$message$gap$rest';
    }
    return '$message$clause';
  }
}
