// The production bridge-health listener used to be untested: deleting it from
// main.dart left every test green because tests injected health directly.
// These tests exercise the wiring helper and pin its use in main.dart.

import 'dart:io';

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_wiring.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('wireBridgeHealth pushes the current value and follows changes', () {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    final health = ValueNotifier<BridgeHealth>(const BridgeHealth.starting());
    addTearDown(health.dispose);

    final release = wireBridgeHealth(health, controller);
    addTearDown(release);
    expect(controller.bridgeHealth.state, BridgeState.starting);

    health.value = const BridgeHealth.ready(detail: '回读正常');
    expect(controller.bridgeHealth.state, BridgeState.ready);
    expect(controller.bridgeHealth.detail, '回读正常');

    health.value = const BridgeHealth.failed(detail: '未找到虚拟声卡 soundcore Work');
    expect(controller.bridgeHealth.isFailed, isTrue);
  });

  test('main.dart keeps the production wiring call and retains its handle', () {
    final main = File('lib/main.dart').readAsStringSync();
    expect(main, contains('wireBridgeHealth(bridge.health, controller)'));
    expect(
      main,
      contains(
        'bridgeHealthRelease.retain(wireBridgeHealth(bridge.health, controller));',
      ),
      reason: 'main.dart must retain the returned release handle',
    );
    expect(main, isNot(contains('bridge.health.addListener')));
  });

  test('wireBridgeHealth returns an idempotent release handle', () {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    final health = ValueNotifier<BridgeHealth>(const BridgeHealth.starting());
    addTearDown(health.dispose);

    final Object? handle = Function.apply(wireBridgeHealth, <Object?>[
      health,
      controller,
    ]);
    expect(
      handle,
      isA<void Function()>(),
      reason: 'wireBridgeHealth must return a release handle',
    );
    final release = handle! as void Function();

    health.value = const BridgeHealth.ready(detail: '回读正常');
    expect(controller.bridgeHealth.isReady, isTrue);

    release();
    expect(release, returnsNormally, reason: 'release must be idempotent');

    health.value = const BridgeHealth.failed(
      detail: '未找到虚拟声卡 soundcore Work',
    );
    expect(
      controller.bridgeHealth.isReady,
      isTrue,
      reason: 'a released listener must stop pushing health changes',
    );
    expect(controller.bridgeHealth.isFailed, isFalse);
  });
}
