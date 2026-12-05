// P3: BridgeService profile writes must never reach the developer's real
// `~/Library/Application Support/AnkerRecorder/audio_profile.json`.
//
// `test/flutter_test_config.dart` installs `BridgeService.debugProfileFileOverride`
// for every test file. These tests prove the seam is actually consulted (not
// merely declared): a profile write lands in the per-file temp root, an
// explicit `BridgeService.forTesting(profileFile: ...)` still wins, and the
// shared singleton the controller uses resolves the same way.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late File profileFile;

  setUp(() async {
    final override = BridgeService.debugProfileFileOverride;
    if (override == null) {
      fail('flutter_test_config.dart did not install the P3 profile seam');
    }
    profileFile = override;
    if (profileFile.existsSync()) {
      await profileFile.delete();
    }
  });

  test('the harness override is a temp file, not the production path', () {
    expect(
      profileFile.path,
      endsWith(
        '${Platform.pathSeparator}AnkerRecorder'
        '${Platform.pathSeparator}audio_profile.json',
      ),
    );
    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) {
      final production = File(
        '$home/Library/Application Support/AnkerRecorder/audio_profile.json',
      );
      expect(
        profileFile.path,
        isNot(production.path),
        reason: 'the harness must not point at the developer\'s real profile',
      );
    }
    expect(profileFile.existsSync(), isFalse);
  });

  test(
    'forTesting without a profileFile writes the harness override',
    () async {
      final service = BridgeService.forTesting();
      expect(service.profile, AudioProfile.shirt);

      await service.setProfile(AudioProfile.close);
      await service.debugProfileWritesIdle;

      expect(service.profile, AudioProfile.close);
      expect(profileFile.existsSync(), isTrue);
      expect(jsonDecode(await profileFile.readAsString()), {
        'profile': 'close',
      });
      expect(File('${profileFile.path}.tmp').existsSync(), isFalse);
    },
  );

  test('the shared instance writes the harness override', () async {
    final service = BridgeService.instance;
    expect(service.profile, AudioProfile.shirt);

    await service.setProfile(AudioProfile.far);
    await service.debugProfileWritesIdle;

    expect(service.profile, AudioProfile.far);
    expect(profileFile.existsSync(), isTrue);
    expect(jsonDecode(await profileFile.readAsString()), {'profile': 'far'});
  });

  test('an explicit forTesting profileFile still wins', () async {
    final explicit = File('${profileFile.parent.path}/explicit_profile.json');
    if (explicit.existsSync()) await explicit.delete();
    addTearDown(() async {
      if (explicit.existsSync()) await explicit.delete();
    });

    final service = BridgeService.forTesting(profileFile: explicit);
    await service.setProfile(AudioProfile.close);
    await service.debugProfileWritesIdle;

    expect(explicit.existsSync(), isTrue);
    expect(jsonDecode(await explicit.readAsString()), {'profile': 'close'});
    expect(
      profileFile.existsSync(),
      isFalse,
      reason: 'the harness file must stay untouched',
    );
  });
}
