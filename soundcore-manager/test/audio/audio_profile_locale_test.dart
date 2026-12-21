// Audio profile labels and descriptions: zh keeps legacy copy, en maps to the
// generated menu/profile keys, and ids/ordering/recommendation stay fixed.

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('enum ids, ordering and parsing are unchanged', () {
    expect(
      AudioProfile.values.map((profile) => profile.id).toList(),
      ['far', 'shirt', 'close', 'off'],
    );
    expect(AudioProfile.parse('far'), AudioProfile.far);
    expect(AudioProfile.parse(' shirt '), AudioProfile.shirt);
    expect(AudioProfile.parse('close'), AudioProfile.close);
    expect(AudioProfile.parse('off'), AudioProfile.off);
    expect(AudioProfile.parse(null), AudioProfile.shirt);
    expect(AudioProfile.parse('unknown'), AudioProfile.shirt);
    expect(selfTestFloorDb, lessThan(0));
    expect(
      recommendProfileForSelfTest(rmsDb: -50, peakDb: -10),
      AudioProfile.far,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -30, peakDb: -3),
      AudioProfile.close,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -30, peakDb: -10),
      isNull,
    );
  });

  test('zh labels and descriptions keep the legacy bytes', () {
    expect(AudioProfile.far.label, '远端');
    expect(AudioProfile.shirt.label, '衣领');
    expect(AudioProfile.close.label, '贴嘴');
    expect(AudioProfile.off.label, '原声');
    expect(AudioProfile.far.description, zh.profileFarDescription);
    expect(AudioProfile.shirt.description, zh.profileShirtDescription);
    expect(AudioProfile.close.description, zh.profileCloseDescription);
    expect(AudioProfile.off.description, zh.profileOffDescription);
    expect(
      AudioProfile.far.description,
      '设备放在桌面或房间另一侧；强 AGC、噪声门、轻微存在感提升',
    );
  });

  test('en labels and descriptions use generated copy without CJK', () {
    AppL10n.apply(const Locale('en'));
    final labels = <AudioProfile, String>{
      AudioProfile.far: en.menuProfileFar,
      AudioProfile.shirt: en.menuProfileShirt,
      AudioProfile.close: en.menuProfileClose,
      AudioProfile.off: en.menuProfileOff,
    };
    final descriptions = <AudioProfile, String>{
      AudioProfile.far: en.profileFarDescription,
      AudioProfile.shirt: en.profileShirtDescription,
      AudioProfile.close: en.profileCloseDescription,
      AudioProfile.off: en.profileOffDescription,
    };
    for (final profile in AudioProfile.values) {
      expect(profile.label, labels[profile], reason: profile.id);
      expect(profile.description, descriptions[profile], reason: profile.id);
      expect(_cjk.hasMatch(profile.label), isFalse, reason: profile.id);
      expect(_cjk.hasMatch(profile.description), isFalse, reason: profile.id);
    }
    expect(AudioProfile.shirt.label, 'Collar');
    expect(AudioProfile.shirt.label, isNot('衣领'));
    expect(AudioProfile.off.description, isNot(zh.profileOffDescription));
  });

  test('projections react to runtime locale switches', () {
    expect(AudioProfile.close.label, zh.menuProfileClose);
    AppL10n.apply(const Locale('en'));
    expect(AudioProfile.close.label, en.menuProfileClose);
    expect(AudioProfile.close.description, en.profileCloseDescription);
    AppL10n.apply(const Locale('zh'));
    expect(AudioProfile.close.label, zh.menuProfileClose);
    expect(AudioProfile.close.description, zh.profileCloseDescription);
  });
}
