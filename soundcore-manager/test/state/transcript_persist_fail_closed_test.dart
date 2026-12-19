// Transcript-store write path when the startup load failed.
//
// `transcripts.json` is rewritten with `.tmp` + rename: the write replaces the
// file wholesale, it never merges. If the startup load could not read or adopt
// the stored file, the in-memory table never saw those bytes, so any later
// save would replace a user's whole transcript library with a table that was
// never read from disk.
//
// The contract pinned here:
//   * once the load failed, every transcript write is skipped and the stored
//     bytes stay byte-identical — including writes triggered by actions that
//     are not about transcripts at all (a local rename, a speaker alias);
//   * the in-memory table stays usable, so the action itself still succeeds;
//   * a strict caller sees an explicit failure instead of silently losing the
//     write, while a non-strict caller stays silent (no error banner);
//   * a load that *succeeded* still persists — the guard may not turn into
//     "never write anything".
//
// Synthetic data only: the corrupt placeholder and the tiny export files are
// made up by this file.

import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;
late Directory _exports;

/// Wipes every on-disk artifact the previous test may have left behind.
void _resetLocalState() {
  final transcripts = _root.transcriptsFile;
  final type = FileSystemEntity.typeSync(transcripts.path);
  if (type == FileSystemEntityType.directory) {
    Directory(transcripts.path).deleteSync(recursive: true);
  } else if (type == FileSystemEntityType.file) {
    File(transcripts.path).deleteSync();
  }
  final temporary = File('${transcripts.path}.tmp');
  if (temporary.existsSync()) temporary.deleteSync();
  if (_exports.existsSync()) {
    _exports.deleteSync(recursive: true);
  }
  _exports.createSync(recursive: true);
}

Uint8List _corruptStoreBytes() =>
    Uint8List.fromList('{not valid json'.codeUnits);

void _writeCorruptStore() {
  _root.transcriptsFile.writeAsBytesSync(_corruptStoreBytes(), flush: true);
}

RecorderController _controller() => _QuietController(
  ble: _NoopBle(),
  loadPersistedState: true,
  persistedDeviceLoader: () async => (bound: false, device: null, info: null),
  audioProfileSink: (_) async {},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_transcript_fail_closed_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() {
    _exports = _root.exportsDir;
    _resetLocalState();
  });

  test('a failed load blocks the speaker-alias write', () async {
    final transcripts = _root.transcriptsFile;
    final original = _corruptStoreBytes();
    _writeCorruptStore();
    final c = _controller();
    addTearDown(c.dispose);
    await c.transcriptsReady;

    // The in-memory table can still be used: the rename action itself must
    // keep working, only its disk write is refused.
    final path = _root.exportPath(1783917001);
    c.transcriptsByPath[path] = '说话人 1：你好';
    final id = c.transcriptSpeakersForPath(path).single.id;
    await c.renameTranscriptSpeaker(path, id, '张三');

    expect(c.speakerAliasesByPath[path], {id: '张三'});
    expect(c.transcriptForPath(path), '张三：你好');
    expect(
      transcripts.readAsBytesSync(),
      original,
      reason: 'a table the app could not read must never replace the file',
    );
    expect(transcripts.existsSync(), isTrue);
    expect(c.errorMessage, isNull, reason: 'a non-strict write stays silent');
  });

  test(
    'a local rename after a failed load moves the file but not the store',
    () async {
      final transcripts = _root.transcriptsFile;
      final original = _corruptStoreBytes();
      _writeCorruptStore();
      final c = _controller();
      addTearDown(c.dispose);
      await c.transcriptsReady;

      const fileId = 1783917012;
      final oldPath = _root.exportPath(fileId);
      File(oldPath).writeAsBytesSync(List<int>.filled(128, 7), flush: true);
      c.exportedPaths = [oldPath];
      c.transcriptsByPath[oldPath] = '说话人 1：你好';

      final newPath = await c.renameLocalExport(oldPath, '周会');

      expect(newPath, isNot(oldPath));
      expect(
        File(newPath).existsSync(),
        isTrue,
        reason: 'the audio file moved',
      );
      expect(File(oldPath).existsSync(), isFalse);
      expect(
        c.transcriptsByPath[newPath],
        '说话人 1：你好',
        reason: 'the in-memory table follows the rename',
      );
      expect(
        transcripts.readAsBytesSync(),
        original,
        reason:
            'an unrelated rename may not rewrite an unread transcript store',
      );
    },
  );

  test(
    'strict writes fail closed while non-strict writes stay silent',
    () async {
      final transcripts = _root.transcriptsFile;
      final original = _corruptStoreBytes();
      _writeCorruptStore();
      final c = _controller();
      addTearDown(c.dispose);
      await c.transcriptsReady;
      // Let the remaining startup notifications drain so the counter below only
      // sees what the write path does.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final printed = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) printed.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);
      var notifies = 0;
      c.addListener(() => notifies++);

      // A strict caller (the WAV cleanup is one) must be able to tell that the
      // write did not happen.
      await expectLater(
        c.persistTranscriptsForTesting(strict: true),
        throwsA(isA<StateError>()),
      );
      // A normal caller stays silent: no exception, no error banner.
      await c.persistTranscriptsForTesting();

      expect(
        transcripts.readAsBytesSync(),
        original,
        reason: 'neither call may replace the unread file',
      );
      expect(
        printed.any((line) => line.contains('[App] 转写库读取失败，已停止写盘')),
        isTrue,
        reason:
            'the refusal must reach the app log exactly like other failures',
      );
      expect(notifies, 0, reason: 'the refusal must not add a UI notification');
      expect(c.errorMessage, isNull);
    },
  );

  test('a readable store still persists', () async {
    // Positive control: no stored file means the load succeeded, so the same
    // rename path must still write.
    expect(_root.transcriptsFile.existsSync(), isFalse);
    final c = _controller();
    addTearDown(c.dispose);
    await c.transcriptsReady;

    final path = _root.exportPath(1783917003);
    c.transcriptsByPath[path] = '说话人 1：你好';
    final id = c.transcriptSpeakersForPath(path).single.id;
    await c.renameTranscriptSpeaker(path, id, '张三');

    final stored = _root.transcriptsFile.readAsStringSync();
    expect(stored, contains('张三'));
    expect(stored, contains('1783917003'));
  });
}

/// [RecorderController] without the storage refresh, whose async stat loop
/// would add notifications that are unrelated to the write path.
class _QuietController extends RecorderController {
  _QuietController({
    required BleService ble,
    required super.loadPersistedState,
    required super.persistedDeviceLoader,
    required super.audioProfileSink,
  }) : super(ble: ble);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

class _NoopBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}
}
