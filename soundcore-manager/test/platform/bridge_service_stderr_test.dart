// Helper stderr decoding robustness.
//
// A malformed UTF-8 byte sequence on the helper's stderr must degrade to the
// replacement character instead of aborting the stream, so a following
// `[Bridge] connected to` line still updates bridge health and no uncaught
// asynchronous error escapes. The decoder also forwards genuine stream errors
// to the service's `onError` channel.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'decodeHelperStderr replaces malformed bytes and keeps later lines',
    () async {
      final lines = await decodeHelperStderr(
        Stream<List<int>>.fromIterable(<List<int>>[
          'ok\n'.codeUnits,
          <int>[0xff, 0xfe, 0x0a],
          '[Bridge] connected to 127.0.0.1:17890\n'.codeUnits,
        ]),
      ).toList();

      expect(lines, hasLength(3));
      expect(lines[0], 'ok');
      expect(lines[1], contains('\uFFFD'));
      expect(lines[2], '[Bridge] connected to 127.0.0.1:17890');
    },
  );

  test('decodeHelperStderr forwards stream errors', () async {
    final controller = StreamController<List<int>>();
    final decoded = decodeHelperStderr(controller.stream).toList();
    final observed = decoded.then<Object?>(
      (lines) => lines,
      onError: (Object error) => error,
    );
    controller.addError(StateError('stderr stream failed'));
    await controller.close();
    expect(await observed, isA<StateError>());
  });

  test(
    'malformed stderr bytes still let the following helper line update health',
    () async {
      final temp = Directory.systemTemp.createTempSync('bridge_stderr_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final logs = <String>[];
      final entered = Completer<void>();
      Process? child;
      final service = BridgeService.forTesting(
        launch: () async {
          final process = await Process.start('/bin/sh', const [
            '-c',
            "printf '\\377\\376\\n[Bridge] connected to 127.0.0.1:17890\\n' "
                '>&2; exec cat',
          ]);
          child = process;
          if (!entered.isCompleted) entered.complete();
          return process;
        },
        logSink: logs.add,
        profileFile: File('${temp.path}/audio_profile.json'),
        logFile: File('${temp.path}/soundcore-bridge.log'),
      );
      addTearDown(() async {
        try {
          await service.stop();
        } catch (_) {
          // Best effort cleanup.
        }
        try {
          child?.kill(ProcessSignal.sigkill);
        } catch (_) {
          // Already gone.
        }
      });

      service.start();
      await entered.future.timeout(const Duration(seconds: 5));
      final clock = Stopwatch()..start();
      while (service.health.value.tcpAxis != BridgeAxisState.up &&
          clock.elapsed < const Duration(seconds: 3)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(
        service.health.value.tcpAxis,
        BridgeAxisState.up,
        reason:
            'helper lines after malformed bytes must still be observed: $logs',
      );
      expect(logs, contains('[Bridge] connected to 127.0.0.1:17890'));
    },
  );
}
