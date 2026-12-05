import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('audio profile ids parse and fall back to shirt', () {
    expect(AudioProfile.parse('far'), AudioProfile.far);
    expect(AudioProfile.parse('shirt'), AudioProfile.shirt);
    expect(AudioProfile.parse('close'), AudioProfile.close);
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
  });
}
