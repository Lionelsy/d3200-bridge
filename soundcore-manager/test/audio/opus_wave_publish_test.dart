// WAV publication must never lose the previous take.
//
// `OpusWave.convertRawFile` writes `<id>.wav.part` and then publishes it. The
// old code deleted the target before renaming, so a crash (or a failed rename)
// between the two steps destroyed the WAV a previous conversion had already
// produced. The commit is now a single `rename(2)`, which replaces the target
// atomically; a failed conversion leaves both the previous WAV and no partial
// behind.
//
// The host test runner has no libopus, so a `.opus` payload always fails to
// decode — which is exactly the failure path these tests need. Only the file
// protocol is exercised: no device, no BLE, no ports.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_wave.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('anker_opus_wave_');
  });

  tearDown(() async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('publishing replaces an existing wav atomically', () async {
    final wav = File(p.join(dir.path, '123.wav'));
    final partial = File('${wav.path}.part');
    final previous = List<int>.generate(64, (i) => i);
    final replacement = List<int>.generate(80, (i) => 0xFF - i);
    await wav.writeAsBytes(previous, flush: true);
    await partial.writeAsBytes(replacement, flush: true);

    await OpusWave.debugPublishPartial(partial, wav.path);

    expect(await wav.readAsBytes(), replacement);
    expect(
      await partial.exists(),
      isFalse,
      reason: 'the partial is consumed by the rename',
    );
  });

  test('a failed publish keeps the previous wav', () async {
    final wav = File(p.join(dir.path, '456.wav'));
    final previous = List<int>.generate(32, (i) => 0x40 + i);
    await wav.writeAsBytes(previous, flush: true);

    // No partial exists: the rename cannot succeed.
    final missing = File('${wav.path}.part');
    await expectLater(
      OpusWave.debugPublishPartial(missing, wav.path),
      throwsA(isA<FileSystemException>()),
    );

    expect(await wav.exists(), isTrue);
    expect(
      await wav.readAsBytes(),
      previous,
      reason: 'the target must not be deleted before the rename',
    );
  });

  test('a failed conversion keeps the previous wav and removes the partial',
      () async {
    final opus = File(p.join(dir.path, '789.opus'));
    final wav = File(p.join(dir.path, '789.wav'));
    final previous = List<int>.filled(16, 0x5A);
    await wav.writeAsBytes(previous, flush: true);

    // Empty input is rejected before any file is opened for writing.
    await opus.writeAsBytes(const [], flush: true);
    await expectLater(
      OpusWave.convertRawFile(opus.path),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('文件为空'),
        ),
      ),
    );
    expect(await wav.readAsBytes(), previous);
    expect(await File('${wav.path}.part').exists(), isFalse);

    // A payload libopus cannot decode: the partial exists for a moment and must
    // be removed by the cleanup path.
    await opus.writeAsBytes(const [0xBC], flush: true);
    await expectLater(
      OpusWave.convertRawFile(opus.path),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Opus 解码失败'),
        ),
      ),
    );
    expect(await wav.exists(), isTrue);
    expect(await wav.readAsBytes(), previous);
    expect(
      await File('${wav.path}.part').exists(),
      isFalse,
      reason: 'a crashed conversion must not leave a partial behind',
    );
  });

  test('an ogg input is rejected without leaking the partial', () async {
    final opus = File(p.join(dir.path, '321.opus'));
    final wav = File(p.join(dir.path, '321.wav'));
    final previous = List<int>.filled(24, 0x11);
    await wav.writeAsBytes(previous, flush: true);

    // OggOpus.isOgg checks the first four bytes of the 12-byte prefix.
    await opus.writeAsBytes([
      ...'OggS'.codeUnits,
      ...List<int>.filled(12, 0),
    ], flush: true);

    await expectLater(
      OpusWave.convertRawFile(opus.path),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('需要原始 Opus 帧'),
        ),
      ),
    );

    expect(await wav.readAsBytes(), previous);
    expect(
      await File('${wav.path}.part').exists(),
      isFalse,
      reason: 'the input check runs before a partial is created',
    );
  });

  test('the conversion loop runs on a worker isolate', () {
    final source = File('lib/audio/opus_wave.dart').readAsStringSync();
    expect(source, contains('compute(_convertToPartial'));
    expect(
      source,
      isNot(contains('await _convertToPartial(')),
      reason: 'the conversion loop must not be awaited on the caller',
    );
  });

  test('a held conversion gate touches no file and then fails with the pinned '
      'message', () async {
    final opus = File(p.join(dir.path, '654.opus'));
    final wav = File(p.join(dir.path, '654.wav'));
    await opus.writeAsBytes(const [0xBC], flush: true);
    final gate = Completer<void>();
    OpusWave.debugConvertGate = gate.future;
    addTearDown(() => OpusWave.debugConvertGate = null);

    final future = OpusWave.convertRawFile(opus.path);
    var settled = false;
    final observed = future.then<void>(
      (_) {
        settled = true;
      },
      onError: (Object _) {
        settled = true;
      },
    );
    final expectation = expectLater(
      future,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Opus 解码失败'),
        ),
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(settled, isFalse, reason: 'the gate must hold the conversion open');
    expect(await wav.exists(), isFalse);
    expect(await File('${wav.path}.part').exists(), isFalse);

    gate.complete();
    await expectation;
    await observed;
    expect(await wav.exists(), isFalse);
    expect(
      await File('${wav.path}.part').exists(),
      isFalse,
      reason: 'the caller still removes the partial on failure',
    );
  });
}
