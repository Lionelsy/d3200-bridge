import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('audio profile ids parse and fall back to shirt', () {
    expect(AudioProfile.parse('far'), AudioProfile.far);
    expect(AudioProfile.parse('shirt'), AudioProfile.shirt);
    expect(AudioProfile.parse('close'), AudioProfile.close);
    expect(AudioProfile.parse('off'), AudioProfile.off);
    expect(AudioProfile.off.id, 'off');
    expect(AudioProfile.off.label, '原声');
    // The settings page builds its SegmentedButton from the enum order and the
    // native legacy menu mirrors it, so the bypass mode stays last and the
    // three placement presets keep their order.
    expect(
      AudioProfile.values.map((profile) => profile.id),
      ['far', 'shirt', 'close', 'off'],
    );
    expect(
      AudioProfile.values.map((profile) => profile.label),
      ['远端', '衣领', '贴嘴', '原声'],
    );
    expect(AudioProfile.parse(null), AudioProfile.shirt);
    expect(AudioProfile.parse('unknown'), AudioProfile.shirt);
  });

  test('app settings persist the audio profile', () {
    expect(const AppSettings().audioProfile, 'shirt');
    final loaded = AppSettings.fromJson(const {'audioProfile': 'close'});
    expect(loaded.audioProfile, 'close');
    expect(AudioProfile.parse(loaded.audioProfile), AudioProfile.close);
    expect(loaded.copyWith(audioProfile: 'far').audioProfile, 'far');
    expect(loaded.toJson()['audioProfile'], 'close');

    // The bypass mode must round-trip through the settings file like the
    // placement presets; `fromJson` keeps the id verbatim.
    final off = AppSettings.fromJson(const {'audioProfile': 'off'});
    expect(off.audioProfile, 'off');
    expect(AudioProfile.parse(off.audioProfile), AudioProfile.off);
    expect(off.toJson()['audioProfile'], 'off');
    expect(
      const AppSettings().copyWith(audioProfile: 'off').audioProfile,
      'off',
    );
  });
}
