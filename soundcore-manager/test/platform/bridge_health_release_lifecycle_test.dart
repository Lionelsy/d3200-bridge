// Lifecycle coverage for the bridge-health listener: the holder itself, its
// integration with wireBridgeHealth, the root widget's dispose hook, and the
// production wiring order in main.dart.

import 'dart:io';

import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_wiring.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/settings_surface_isolation.dart';

class _TrackedHealth extends ValueNotifier<BridgeHealth> {
  _TrackedHealth(super.value);

  int removeListenerCalls = 0;

  @override
  void removeListener(VoidCallback listener) {
    removeListenerCalls++;
    super.removeListener(listener);
  }
}

String _stripComments(String source) {
  final withoutBlocks = source.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
  return withoutBlocks.replaceAll(RegExp(r'//[^\n]*'), '');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  test('BridgeHealthRelease releases once and safely handles late retain', () {
    var calls = 0;
    final holder = BridgeHealthRelease();
    expect(holder.isRetained, isFalse);

    holder.dispose();
    expect(calls, 0);
    holder.dispose();
    expect(calls, 0);

    holder.retain(() => calls++);
    expect(
      calls,
      1,
      reason: 'a retain after dispose must release the listener immediately',
    );
    expect(holder.isRetained, isFalse);
  });

  test('BridgeHealthRelease rejects a second active retain', () {
    var firstCalls = 0;
    var secondCalls = 0;
    final holder = BridgeHealthRelease();
    addTearDown(holder.dispose);

    holder.retain(() => firstCalls++);
    expect(holder.isRetained, isTrue);
    expect(
      () => holder.retain(() => secondCalls++),
      throwsStateError,
      reason: 'a holder must not silently replace an active listener',
    );
    expect(holder.isRetained, isTrue);

    holder.dispose();
    expect(firstCalls, 1);
    expect(secondCalls, 0);
    holder.dispose();
    expect(firstCalls, 1);
    expect(holder.isRetained, isFalse);
  });

  test('holder plus wireBridgeHealth follows health until disposal', () {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    final health = _TrackedHealth(const BridgeHealth.starting());
    addTearDown(health.dispose);
    final holder = BridgeHealthRelease();
    addTearDown(holder.dispose);

    holder.retain(wireBridgeHealth(health, controller));
    expect(holder.isRetained, isTrue);
    expect(controller.bridgeHealth.state, BridgeState.starting);

    health.value = const BridgeHealth.ready(detail: '回读正常');
    expect(controller.bridgeHealth.isReady, isTrue);

    holder.dispose();
    expect(holder.isRetained, isFalse);
    expect(health.removeListenerCalls, 1);

    health.value = const BridgeHealth.failed(
      detail: '未找到虚拟声卡 soundcore Work',
    );
    expect(
      controller.bridgeHealth.isReady,
      isTrue,
      reason: 'a disposed holder must release the controller listener',
    );
    holder.dispose();
    expect(health.removeListenerCalls, 1);
  });

  testWidgets('SoundcoreManagerApp disposes the bridge health holder', (
    tester,
  ) async {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    final health = _TrackedHealth(const BridgeHealth.starting());
    addTearDown(health.dispose);
    final holder = BridgeHealthRelease();
    addTearDown(holder.dispose);
    holder.retain(wireBridgeHealth(health, controller));

    await tester.pumpWidget(
      SoundcoreManagerApp(
        controller: controller,
        bridgeHealthRelease: holder,
      ),
    );
    expect(holder.isRetained, isTrue);

    health.value = const BridgeHealth.ready(detail: '回读正常');
    await tester.pump();
    expect(controller.bridgeHealth.isReady, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(holder.isRetained, isFalse);
    expect(health.removeListenerCalls, 1);

    health.value = const BridgeHealth.failed(
      detail: '未找到虚拟声卡 soundcore Work',
    );
    await tester.pump();
    expect(
      controller.bridgeHealth.isReady,
      isTrue,
      reason: 'unmounting the root widget must release the listener',
    );
  });

  test('main.dart retains and disposes the bridge health listener', () {
    final source = _stripComments(File('lib/main.dart').readAsStringSync());

    final controllerAt = source.indexOf('final controller = RecorderController();');
    final holderAt = source.indexOf(
      'final bridgeHealthRelease = BridgeHealthRelease();',
    );
    final shutdownAt = source.indexOf('final shutdown = AppShutdownCoordinator(');
    expect(controllerAt, isNonNegative);
    expect(holderAt, greaterThan(controllerAt));
    expect(shutdownAt, greaterThan(holderAt));

    final bridgeStartAt = source.indexOf('bridge.start();');
    final retainAt = source.indexOf(
      'bridgeHealthRelease.retain(wireBridgeHealth(bridge.health, controller));',
    );
    final runAppAt = source.indexOf('runApp(SoundcoreManagerApp(');
    expect(retainAt, greaterThan(bridgeStartAt));
    expect(runAppAt, greaterThan(retainAt));
    expect(
      source.substring(bridgeStartAt, retainAt),
      isNot(contains('await ')),
      reason: 'retaining the listener must stay synchronous during startup',
    );

    final stopBridgeAt = source.indexOf('stopBridge: () async {');
    final stopCallAt = source.indexOf(
      'await BridgeService.instance.stop();',
      stopBridgeAt,
    );
    final stopDisposeAt = source.indexOf(
      'bridgeHealthRelease.dispose();',
      stopBridgeAt,
    );
    expect(stopBridgeAt, isNonNegative);
    expect(stopDisposeAt, greaterThan(stopBridgeAt));
    expect(stopDisposeAt, lessThan(stopCallAt));

    final shutdownAtEnd = source.indexOf('shutdown.handleShutdownCall()');
    final exitDisposeAt = source.indexOf(
      'bridgeHealthRelease.dispose();',
      shutdownAtEnd,
    );
    final exitReturnAt = source.indexOf(
      'return AppExitResponse.exit;',
      shutdownAtEnd,
    );
    expect(exitDisposeAt, greaterThan(shutdownAtEnd));
    expect(exitDisposeAt, lessThan(exitReturnAt));

    final runAppEnd = source.indexOf('markFirstFrameOnNextFrame(startup)');
    expect(
      source.substring(runAppAt, runAppEnd),
      contains('bridgeHealthRelease: bridgeHealthRelease'),
    );

    expect(
      RegExp(r'wireBridgeHealth\(bridge\.health, controller\);')
          .hasMatch(source),
      isFalse,
      reason: 'main.dart must not drop the returned release handle',
    );
    expect(
      'wireBridgeHealth('.allMatches(source).length,
      1,
      reason: 'only one production wiring call is expected',
    );
    expect(source, isNot(contains('bridge.health.addListener')));
  });
}
