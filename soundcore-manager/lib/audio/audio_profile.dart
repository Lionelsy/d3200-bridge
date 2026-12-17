import 'live_level_meter.dart';

/// Placement presets applied by the bundled `pcm2blackhole` bridge.
///
/// The device itself has no scene-mode command, so these only change the
/// software DSP before the PCM reaches the virtual microphone.
enum AudioProfile {
  far('far', '远端', '设备放在桌面或房间另一侧；强 AGC、噪声门、轻微存在感提升'),
  shirt('shirt', '衣领', '夹在衣领/胸前，距嘴约 15–30 cm；去衣物低频、中度 AGC'),
  close('close', '贴嘴', '麦克风正对嘴，距离 10 cm 以内；衰减为主、防爆音限幅'),
  off('off', '原声', '关闭软件声场处理，直接输出原始解码音频');

  const AudioProfile(this.id, this.label, this.description);

  final String id;
  final String label;
  final String description;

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
