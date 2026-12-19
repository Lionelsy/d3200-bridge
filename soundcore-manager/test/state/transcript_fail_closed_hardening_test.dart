// Transcript-store fail-closed behaviour when the stored file is unreadable.
//
// `transcript_persist_fail_closed_test.dart` covers a syntactically corrupt
// file. These cases pin the IO-failure path instead:
//   * `TranscriptStore.loadResult()` returns `ok: false` with empty tables,
//     reports one failed timing measurement to `loadTimingSink`, and leaves the
//     original bytes untouched;
//   * a controller whose startup load failed keeps its in-memory table usable,
//     throws the documented `StateError` for a strict persist, stays silent and
//     notification-free for a non-strict persist, and never rewrites the file.
//
// The unreadable file is a regular file with mode `000` inside the per-file
// test root; its bytes are restored to `644` before cleanup so the temp tree
// can always be removed.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/startup_timeline.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;
late Directory _exports;

String _validStoreJson() =>
    '{"version":2,"byPath":{"/tmp/synthetic.opus":"说话人 1：你好"},'
    '"byFileId":{"1783917001":"说话人 1：你好"}}';

void _chmod(String path, String mode) {
  final result = Process.runSync('chmod', [mode, path]);
  expect(result.exitCode, 0, reason: 'chmod $mode $path failed');
}

void _resetLocalState() {
  final transcripts = _root.transcriptsFile;
  if (transcripts.existsSync()) {
    Process.runSync('chmod', ['644', transcripts.path]);
  }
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

RecorderController _controller() => _QuietController(
  ble: _NoopBle(),
  loadPersistedState: true,
  persistedDeviceLoader: () async => (bound: false, device: null, info: null),
  audioProfileSink: (_) async {},
);

Future<void> _waitUntil(bool Function() predicate, String description) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $description');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_transcript_io_fail_closed_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() {
    _exports = _root.exportsDir;
    _resetLocalState();
  });

  test('loadResult reports an unreadable file as a failed load and still '
      'reports timing', () async {
    final file = _root.transcriptsFile;
    final original = utf8.encode(_validStoreJson());
    file.writeAsBytesSync(original, flush: true);
    _chmod(file.path, '000');
    addTearDown(() {
      try {
        _chmod(file.path, '644');
      } catch (_) {}
    });

    final timings = <TranscriptLoadTiming>[];
    TranscriptStore.loadTimingSink = timings.add;
    addTearDown(() => TranscriptStore.loadTimingSink = null);

    final result = await TranscriptStore.loadResult();

    expect(result.ok, isFalse, reason: 'an unreadable file is a failure');
    expect(result.data.byPath, isEmpty);
    expect(result.data.byFileId, isEmpty);
    expect(result.data.aliasesByPath, isEmpty);
    expect(result.data.aliasesByFileId, isEmpty);
    expect(result.data.metadata, isEmpty);
    expect(result.data.translations, isEmpty);
    expect(
      timings,
      hasLength(1),
      reason: 'the finally block reports exactly one measurement',
    );
    expect(timings.single.ok, isFalse);
    expect(
      timings.single.bytes,
      original.length,
      reason: 'the file length is measured before the failing read',
    );

    _chmod(file.path, '644');
    expect(
      file.readAsBytesSync(),
      original,
      reason: 'a failed load must never rewrite the stored bytes',
    );
  });

  test('a controller on an unreadable store fails closed on strict writes and '
      'stays silent on non-strict writes', () async {
    final file = _root.transcriptsFile;
    final original = utf8.encode(_validStoreJson());
    file.writeAsBytesSync(original, flush: true);
    _chmod(file.path, '000');
    addTearDown(() {
      try {
        _chmod(file.path, '644');
      } catch (_) {}
    });

    final c = _controller();
    addTearDown(c.dispose);
    await c.transcriptsReady;

    // Let the remaining startup publishers settle before counting listener
    // notifications: settings, the local export scan, the startup ASR restore
    // and any queued device persistence.
    await _waitUntil(() => c.settingsReady, 'settings load');
    await _waitUntil(() => c.localLibraryLoaded, 'local export scan');
    await c.setAsrEnabled(false);
    await c.devicePersistenceIdle;

    // The in-memory table stays usable for the current run.
    final path = _root.exportPath(1783917100);
    c.transcriptsByPath[path] = '说话人 1：你好';

    await expectLater(
      c.persistTranscriptsForTesting(strict: true),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '转写库读取失败，已停止写盘',
        ),
      ),
    );

    var notifies = 0;
    c.addListener(() => notifies++);
    await c.persistTranscriptsForTesting();
    expect(notifies, 0, reason: 'the silent refusal must not notify the UI');
    expect(c.errorMessage, isNull);
    expect(c.transcriptsByPath[path], '说话人 1：你好');

    _chmod(file.path, '644');
    expect(
      file.readAsBytesSync(),
      original,
      reason: 'neither persist call may rewrite an unread transcript store',
    );
  });
}

/// [RecorderController] without the storage refresh stat loop.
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
