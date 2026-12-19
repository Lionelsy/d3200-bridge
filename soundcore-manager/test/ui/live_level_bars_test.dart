// The five hero level bars are driven by the narrow live level signal.
//
// `LiveLevelBars` is a leaf widget: it owns no controller, no timer and no
// global notification. It renders five 3x12 bars from a `ValueListenable` and
// keeps the documented static look when there is no data (visual spec §6.5,
// §9.1) or when the system asks for reduced motion. The idle alpha (0.35) is
// `AppOpacity.idleWave`, shared with the old static placeholder.

import 'dart:typed_data';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/live_level_bars.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const Color _active = Color(0xFFFF0000);
const Color _idle = Color(0xFF00FF00);

LiveLevelMeter _meter() {
  final meter = LiveLevelMeter();
  addTearDown(meter.dispose);
  return meter;
}

/// PCM16 little-endian bytes for [count] identical [amplitude] samples.
Uint8List _const(int count, int amplitude) {
  final data = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

Future<void> _pumpBars(
  WidgetTester tester,
  LiveLevelMeter meter, {
  bool reduceMotion = false,
  Color activeColor = _active,
  Color idleColor = _idle,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(disableAnimations: reduceMotion),
          child: Scaffold(
            body: LiveLevelBars(
              level: meter,
              activeColor: activeColor,
              idleColor: idleColor,
            ),
          ),
        ),
      ),
    ),
  );
}

/// The bar colour the widget is currently configured to paint.
///
/// Reads the widget config (the animation target), not the render object, so
/// a 100 ms `AnimatedContainer` does not have to finish before the assertion.
Color _barColor(WidgetTester tester, int index) {
  final widget = tester.widget(find.byKey(ValueKey('live-level-bar-$index')));
  if (widget is AnimatedContainer) {
    final decoration = widget.decoration;
    expect(decoration, isA<BoxDecoration>());
    return (decoration! as BoxDecoration).color!;
  }
  if (widget is Container) {
    final decoration = widget.decoration;
    if (decoration is BoxDecoration && decoration.color != null) {
      return decoration.color!;
    }
    return widget.color!;
  }
  fail('unexpected bar widget: ${widget.runtimeType}');
}

int _activeBars(WidgetTester tester, Color activeColor) {
  var active = 0;
  for (var i = 0; i < 5; i++) {
    if (_barColor(tester, i) == activeColor) active++;
  }
  return active;
}

void main() {
  testWidgets('five bars follow the level notifier', (tester) async {
    final meter = _meter();
    await _pumpBars(tester, meter);

    // No window flushed yet: the static five-bar baseline.
    expect(find.byKey(const ValueKey('live-level-bar-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('live-level-bar-4')), findsOneWidget);
    expect(_activeBars(tester, _active), 0);

    // 1000 / 32768 = -30.3 dBFS: above -48 and -36, below -24 -> 2 bars.
    meter.addPcm16(_const(4800, 1000));
    await tester.pump();
    expect(meter.value.litBars, 2);
    expect(_activeBars(tester, _active), 2);

    // Full scale: all five thresholds are crossed.
    meter.addPcm16(_const(4800, 32767));
    await tester.pump();
    expect(meter.value.litBars, 5);
    expect(_activeBars(tester, _active), 5);
  });

  testWidgets('no data renders the five 0.35 idle bars', (tester) async {
    final meter = _meter();
    // Exactly what the live hero passes: the idle bars are 35% white.
    final heroIdle = Colors.white.withValues(alpha: AppOpacity.idleWave);
    await _pumpBars(
      tester,
      meter,
      activeColor: AppColors.waveOnHero,
      idleColor: heroIdle,
    );

    expect(
      meter.value,
      LiveLevel.silent,
      reason: 'a fresh meter has no data to show',
    );
    expect(_activeBars(tester, AppColors.waveOnHero), 0);
    for (var i = 0; i < 5; i++) {
      expect(
        _barColor(tester, i),
        heroIdle,
        reason:
            'an unlit bar must keep the 0.35 idle colour of the old static '
            'placeholder',
      );
      expect(
        tester.getSize(find.byKey(ValueKey('live-level-bar-$i'))),
        const Size(3, 12),
        reason: 'the hero level row stays 12 pt tall (visual spec §6.5)',
      );
    }
    expect(AppOpacity.idleWave, 0.35);
  });

  testWidgets('reduce motion renders static bars and ignores later levels', (
    tester,
  ) async {
    final meter = _meter();
    await _pumpBars(tester, meter, reduceMotion: true);

    meter.addPcm16(_const(4800, 32767));
    await tester.pump();
    expect(
      meter.value.litBars,
      5,
      reason: 'the meter itself still updates; only the widget ignores it',
    );
    expect(
      _activeBars(tester, _active),
      0,
      reason:
          'Reduce Motion keeps the static five bars instead of animating a '
          '10 Hz level (visual spec §9.1)',
    );
    for (var i = 0; i < 5; i++) {
      expect(_barColor(tester, i), _idle);
    }
  });
}
