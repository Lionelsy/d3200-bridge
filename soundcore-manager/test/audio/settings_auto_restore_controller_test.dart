// 控制器对默认输入守护开关的窄透传契约：
// `autoRestoreDefaultInput` / `setAutoRestoreDefaultInput(bool)` 只委托给
// AudioInputService，等待服务完成后才在未 dispose 时通知一次。

import 'dart:async';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_controls_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(AudioInputService.debugResetInstanceState);
  tearDown(AudioInputService.debugResetInstanceState);

  ({RecorderController controller, RecordingAudioInputService service}) build({
    bool autoDispose = true,
  }) {
    final service = RecordingAudioInputService();
    final controller = RecorderController(
      loadPersistedState: false,
      audioInputService: service,
    );
    if (autoDispose) addTearDown(controller.dispose);
    return (controller: controller, service: service);
  }

  test('getter 直接透传 AudioInputService 的当前值', () {
    final (:controller, :service) = build();
    expect(controller.autoRestoreDefaultInput, isFalse);

    service.autoRestore = true;
    expect(controller.autoRestoreDefaultInput, isTrue);

    service.autoRestore = false;
    expect(controller.autoRestoreDefaultInput, isFalse);
  });

  test('setter 委托服务，等服务完成后 notifyListeners 一次', () async {
    final (:controller, :service) = build();
    var notifications = 0;
    controller.addListener(() => notifications++);

    service.setAutoRestoreGate = Completer<void>();
    var completed = false;
    final future = controller
        .setAutoRestoreDefaultInput(true)
        .whenComplete(() => completed = true);

    await Future<void>.delayed(Duration.zero);
    expect(service.setAutoRestoreCalls, [true]);
    expect(completed, isFalse, reason: '服务未完成前 setter 不得提前完成');
    expect(notifications, 0, reason: '服务未完成前不得通知 UI');
    expect(controller.autoRestoreDefaultInput, isFalse);

    service.setAutoRestoreGate!.complete();
    await future;

    expect(completed, isTrue);
    expect(service.autoRestore, isTrue);
    expect(controller.autoRestoreDefaultInput, isTrue);
    expect(notifications, 1);
  });

  test('setter 的关闭调用同样只通知一次', () async {
    final (:controller, :service) = build();
    service.autoRestore = true;
    var notifications = 0;
    controller.addListener(() => notifications++);

    await controller.setAutoRestoreDefaultInput(false);

    expect(service.setAutoRestoreCalls, [false]);
    expect(service.autoRestore, isFalse);
    expect(controller.autoRestoreDefaultInput, isFalse);
    expect(notifications, 1);
  });

  test('dispose 后才完成 setter：不通知、不抛', () async {
    final (:controller, :service) = build(autoDispose: false);
    service.setAutoRestoreGate = Completer<void>();
    final future = controller.setAutoRestoreDefaultInput(true);
    await Future<void>.delayed(Duration.zero);
    expect(service.setAutoRestoreCalls, [true]);

    controller.dispose();
    service.setAutoRestoreGate!.complete();

    await expectLater(future, completes);
    expect(service.autoRestore, isTrue, reason: '服务调用仍应完成');
  });

  test('dispose 后再调用 setter：不抛且不通知', () async {
    final (:controller, :service) = build(autoDispose: false);
    controller.dispose();

    await expectLater(
      controller.setAutoRestoreDefaultInput(true),
      completes,
    );
    expect(service.setAutoRestoreCalls, [true]);
  });
}
