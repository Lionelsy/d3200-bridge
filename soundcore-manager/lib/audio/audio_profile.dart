import '../l10n/app_l10n.dart';
import 'live_level_meter.dart';

/// Placement presets applied by the bundled `pcm2blackhole` bridge.
///
/// The device itself has no scene-mode command, so these only change the
/// software DSP before the PCM reaches the virtual microphone.
enum AudioProfile {
  far('far'),
  shirt('shirt'),
  close('close'),
  off('off');

  const AudioProfile(this.id);

  final String id;

  /// Localized label, projected from the same keys the menu bar uses.
  String get label => switch (this) {
    AudioProfile.far => AppL10n.current.menuProfileFar,
    AudioProfile.shirt => AppL10n.current.menuProfileShirt,
    AudioProfile.close => AppL10n.current.menuProfileClose,
    AudioProfile.off => AppL10n.current.menuProfileOff,
  };

  /// Localized one-line placement description.
  String get description => switch (this) {
    AudioProfile.far => AppL10n.current.profileFarDescription,
    AudioProfile.shirt => AppL10n.current.profileShirtDescription,
    AudioProfile.close => AppL10n.current.profileCloseDescription,
    AudioProfile.off => AppL10n.current.profileOffDescription,
  };

  static AudioProfile parse(String? value) {
    final id = value?.trim();
    for (final profile in values) {
      if (profile.id == id) return profile;
    }
    return AudioProfile.shirt;
  }
}

/// Level at or below which the meter reports no measurable signal.
const double selfTestFloorDb = LiveLevel.floorDb;

/// Suggests a location profile from the self-test window maxima.
///
/// Thresholds mirror the three bridge profiles and are a starting point for
/// on-device calibration: both readings at the floor mean no measurement
/// (`null`); a peak at or above -6 dBFS recommends [AudioProfile.close]
/// before the RMS rule; an RMS at or below -36 dBFS recommends
/// [AudioProfile.far]; everything between returns `null` (no strong opinion).
AudioProfile? recommendProfileForSelfTest({
  required double rmsDb,
  required double peakDb,
}) {
  if (rmsDb <= selfTestFloorDb && peakDb <= selfTestFloorDb) return null;
  if (peakDb >= -6.0) return AudioProfile.close;
  if (rmsDb <= -36.0) return AudioProfile.far;
  return null;
}
