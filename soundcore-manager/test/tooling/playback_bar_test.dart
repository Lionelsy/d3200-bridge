import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The unused `PlaybackBar` widget was deleted instead of being ported.
///
/// The detail page and the shell's compact dock both use `InlinePlayer`; a
/// second transport would reintroduce a divergent surface-card/shadow/10 pt
/// spacing language that the visual spec explicitly forbids. This file is a
/// source-level guard because the widget type itself no longer compiles.
void main() {
  test('the dead PlaybackBar widget stays deleted', () {
    expect(
      File('lib/ui/widgets/playback_bar.dart').existsSync(),
      isFalse,
      reason: 'playback_bar.dart is dead code; detail uses InlinePlayer only',
    );
  });

  test('production sources do not reference PlaybackBar', () {
    final offenders = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final source = entity.readAsStringSync();
      if (source.contains('PlaybackBar') ||
          source.contains('playback_bar.dart')) {
        offenders.add(entity.path);
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: 'no production file may import or define PlaybackBar',
    );
  });

  test('tests do not import the deleted PlaybackBar file', () {
    final offenders = <String>[];
    const self = 'test/tooling/playback_bar_test.dart';
    for (final entity in Directory('test').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('_test.dart')) continue;
      if (entity.path == self) continue;
      final source = entity.readAsStringSync();
      if (source.contains('playback_bar.dart') ||
          source.contains('PlaybackBar')) {
        offenders.add(entity.path);
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: 'a stale test must not keep the deleted widget alive',
    );
  });
}
