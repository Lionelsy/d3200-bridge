// Bounded source open failures must not surface raw I/O details.
//
// LocalPcm16File.open / transcribeBounded validate the local recording before
// any provider work starts. A missing path, an unreadable file or a directory
// named like a recording is reported through the same localized failure type
// as every other bounded-source validation error, with no absolute path in the
// message; otherwise the controller catch-all echoes the raw exception text
// into the user-visible failure and the log. The deleted-after-open case is a
// control: it already reports the localized "changed" failure.
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_pcm_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void _expectSanitizedFailure(
  Object? error,
  String label,
  List<String> secretParts,
) {
  expect(error, isA<LocalTranscriptionFailure>(), reason: label);
  final failure = error as LocalTranscriptionFailure;
  expect(failure.message.trim(), isNotEmpty, reason: label);
  for (final part in secretParts) {
    expect(
      failure.message,
      isNot(contains(part)),
      reason: '$label must not leak $part',
    );
    expect(
      failure.toString(),
      isNot(contains(part)),
      reason: '$label must not leak $part',
    );
  }
}

Future<Object?> _capture(Future<Object?> Function() action) async {
  try {
    await action();
  } catch (error) {
    return error;
  }
  return null;
}

Future<void> _writeWav(String path, int dataLength) async {
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 16000, Endian.little);
  header.setUint32(28, 32000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);
  await File(path).writeAsBytes(
    <int>[...header.buffer.asUint8List(), ...List<int>.filled(dataLength, 0)],
    flush: true,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('anker_bounded_open_err_');
    addTearDown(() async {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    });
  });

  test('missing recordings fail as a path-free LocalTranscriptionFailure', () async {
    final missingWav = p.join(tempDir.path, 'missing_private_note.wav');
    final missingOpus = p.join(tempDir.path, 'missing_private_take.opus');

    final openWav = await _capture(() => LocalPcm16File.open(missingWav));
    _expectSanitizedFailure(openWav, 'open missing wav', <String>[
      tempDir.path,
      'missing_private_note',
    ]);

    final openOpus = await _capture(() => LocalPcm16File.open(missingOpus));
    _expectSanitizedFailure(openOpus, 'open missing opus', <String>[
      tempDir.path,
      'missing_private_take',
    ]);

    var runCalls = 0;
    final bounded = await _capture(
      () => const LocalTranscriptionService().transcribeBounded(
        path: missingWav,
        run: (file, callbacks) async {
          runCalls++;
          return 'unused';
        },
      ),
    );
    _expectSanitizedFailure(bounded, 'bounded missing wav', <String>[
      tempDir.path,
      'missing_private_note',
    ]);
    expect(runCalls, 0);
  });

  test('a directory named like a WAV fails as a path-free failure', () async {
    final dirWav = p.join(tempDir.path, 'secret_folder.wav');
    await Directory(dirWav).create();

    final opened = await _capture(() => LocalPcm16File.open(dirWav));
    _expectSanitizedFailure(opened, 'open directory wav', <String>[
      tempDir.path,
      'secret_folder',
    ]);

    var runCalls = 0;
    final bounded = await _capture(
      () => const LocalTranscriptionService().transcribeBounded(
        path: dirWav,
        run: (file, callbacks) async {
          runCalls++;
          return 'unused';
        },
      ),
    );
    _expectSanitizedFailure(bounded, 'bounded directory wav', <String>[
      tempDir.path,
      'secret_folder',
    ]);
    expect(runCalls, 0);
  });

  test('an unreadable recording fails as a path-free failure at open and reopen', () async {
    final path = p.join(tempDir.path, 'private_locked.wav');
    await _writeWav(path, 32000);

    // Open while readable, then revoke read permission (size and mtime stay
    // unchanged, so verifyUnchanged passes and the next open hits EACCES).
    final file = await LocalPcm16File.open(path);
    Process.runSync('chmod', <String>['000', path]);
    try {
      final reopen = await _capture(() async {
        final source = await file.open();
        await source.close();
        return null;
      });
      _expectSanitizedFailure(reopen, 'reopen unreadable', <String>[
        tempDir.path,
        'private_locked',
      ]);

      var runCalls = 0;
      final bounded = await _capture(
        () => const LocalTranscriptionService().transcribeBounded(
          path: path,
          run: (file, callbacks) async {
            runCalls++;
            return 'unused';
          },
        ),
      );
      _expectSanitizedFailure(bounded, 'bounded unreadable', <String>[
        tempDir.path,
        'private_locked',
      ]);
      expect(runCalls, 0);
    } finally {
      Process.runSync('chmod', <String>['644', path]);
    }
  });

  test('a recording deleted after open still reports the localized change (control)', () async {
    final path = p.join(tempDir.path, 'removed_after_open.wav');
    await _writeWav(path, 32000);

    final file = await LocalPcm16File.open(path);
    await File(path).delete();
    final error = await _capture(() async {
      final source = await file.open();
      await source.close();
      return null;
    });
    _expectSanitizedFailure(error, 'deleted after open', <String>[
      tempDir.path,
      'removed_after_open',
    ]);
  });
}
