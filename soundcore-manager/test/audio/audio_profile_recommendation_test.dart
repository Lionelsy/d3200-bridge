import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the self-test floor matches the live level floor', () {
    expect(selfTestFloorDb, LiveLevel.floorDb);
    expect(selfTestFloorDb, -96.0);
  });

  test('floor readings need no profile change', () {
    expect(
      recommendProfileForSelfTest(rmsDb: -96.0, peakDb: -96.0),
      isNull,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -120.0, peakDb: -110.0),
      isNull,
    );
  });

  test('hot peaks recommend close even when the average is quiet', () {
    expect(
      recommendProfileForSelfTest(rmsDb: -60.0, peakDb: -6.0),
      AudioProfile.close,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -72.0, peakDb: -2.5),
      AudioProfile.close,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -36.0, peakDb: -6.0),
      AudioProfile.close,
      reason: 'peak rule wins over the quiet-average rule',
    );
  });

  test('quiet averages recommend far below the threshold', () {
    expect(
      recommendProfileForSelfTest(rmsDb: -36.0, peakDb: -12.0),
      AudioProfile.far,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -48.0, peakDb: -20.0),
      AudioProfile.far,
    );
  });

  test('unremarkable readings keep the current profile', () {
    expect(
      recommendProfileForSelfTest(rmsDb: -35.99, peakDb: -6.01),
      isNull,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -24.0, peakDb: -12.0),
      isNull,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -30.0, peakDb: -10.0),
      isNull,
    );
  });
}
