// The listener state notifier stays usable after the tap is disposed, and a
// disposed tap reports idle synchronously while keeping its last bind error.

import 'dart:io';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the listener state notifier stays usable after dispose', () async {
    final logs = <String>[];
    final tap = PcmTap(port: 0, logSink: logs.add);
    await IOOverrides.runZoned(
      () => tap.start(),
      serverSocketBind:
          (
            address,
            port, {
            backlog = 0,
            v6Only = false,
            shared = false,
          }) async {
            throw const SocketException('simulated address in use');
          },
    );
    expect(tap.state.value, PcmTapState.failed);
    final error = tap.lastError;
    expect(error, isNotNull);

    await tap.dispose();
    expect(tap.state.value, PcmTapState.idle);
    expect(tap.lastError, same(error));

    // A disposed ValueNotifier asserts on addListener; the tap's notifier
    // must stay usable for late readers and listeners.
    var notified = 0;
    void listener() => notified++;
    tap.state.addListener(listener);
    tap.state.removeListener(listener);
    expect(notified, 0);
  });
}
