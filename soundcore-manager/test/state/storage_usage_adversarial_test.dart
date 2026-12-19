// Adversarial file states and lifecycle races for the local storage hot path.
//
// A full pass counts one synchronous stat per listed path and treats missing,
// directory or broken-link entries as zero bytes. A live take must re-stat
// only its own path with the on-disk size (never the possibly-ahead byte
// counter), and ending the take, changing the path set or disposing must
// invalidate that fast path.

import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;

RecorderController _controller() {
  final c = RecorderController(
    loadPersistedState: false,
    localStorageRefreshMinInterval: const Duration(milliseconds: 20),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListRunTimeout: const Duration(milliseconds: 100),
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory exports;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_storage_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    exports = _root.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
    await exports.create(recursive: true);
  });

  tearDown(() async {
    if (await exports.exists()) await exports.delete(recursive: true);
  });

  test('full pass counts a directory, a broken link and missing paths as '
      'zero while keeping exact stat count', () async {
    final regular = File(p.join(exports.path, '1783920001.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final dirEntry = Directory(p.join(exports.path, '1783920002.opus'))
      ..createSync(recursive: true);
    final broken = Link(p.join(exports.path, '1783920003.opus'))
      ..createSync(p.join(exports.path, 'no-such-target'));
    final missing = p.join(exports.path, '1783920004.opus');
    final c = _controller()
      ..exportedPaths = [regular.path, dirEntry.path, broken.path, missing];

    final stats0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();

    expect(c.localStorageStatCountForTesting - stats0, 4);
    expect(c.localExportBytes, 4);
    expect(c.localExportCount, 4);
  });

  test('live refresh uses the on-disk size even when the stream byte counter '
      'is ahead and catches truncation, deletion and replacement by a '
      'directory', () async {
    final existing = File(p.join(exports.path, '1783920011.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final live = File(p.join(exports.path, '1783920012.opus'))
      ..writeAsBytesSync(List<int>.filled(6, 2));
    final c = _controller()..exportedPaths = [existing.path];
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 4);

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: 1783920012,
        path: live.path,
        bytesReceived: 999,
        takeToken: 1,
      ),
    );
    expect(c.exportedPaths, contains(live.path));

    // Path set changed -> full pass establishes the live baseline, using disk
    // size (6), not the ahead byte counter (999).
    final full0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - full0, 2);
    expect(c.localExportBytes, 10,
        reason: 'bytesReceived must never overstate the disk total');

    // Grow the file; only the live path is re-stat'ed and the total is exact.
    live.writeAsBytesSync(List<int>.filled(10, 3), flush: true);
    final stats1 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - stats1, 1);
    expect(c.localExportBytes, 14);

    // Truncate to zero bytes: still one stat, zero contribution.
    live.writeAsBytesSync(const <int>[], flush: true);
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 4);

    // Replace the live file with a directory at the same path.
    live.deleteSync();
    Directory(live.path).createSync(recursive: true);
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 4,
        reason: 'a non-file entry at the live path counts as zero');

    // Remove it entirely; the vanished live path still matches the disk.
    Directory(live.path).deleteSync();
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 4);
  });

  test('a live path created after the baseline is picked up with one stat',
      () async {
    final existing = File(p.join(exports.path, '1783920021.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final livePath = p.join(exports.path, '1783920022.opus');
    final c = _controller()..exportedPaths = [existing.path, livePath];
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 4, reason: 'the missing live file is zero');

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: 1783920022,
        path: livePath,
        bytesReceived: 200,
        takeToken: 1,
      ),
    );
    // The first refresh with a live path still has no cached live length, so
    // it establishes the baseline with a full pass.
    final full0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - full0, 2);
    expect(c.localExportBytes, 4);

    File(livePath).writeAsBytesSync(List<int>.filled(6, 2), flush: true);
    final stats1 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - stats1, 1);
    expect(c.localExportBytes, 10);
  });

  test('ending the transport clears the live fast path for a full pass',
      () async {
    final existing = File(p.join(exports.path, '1783920031.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final live = File(p.join(exports.path, '1783920032.opus'))
      ..writeAsBytesSync(List<int>.filled(6, 2));
    final c = _controller()..exportedPaths = [existing.path, live.path];
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 10);

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: 1783920032,
        path: live.path,
        bytesReceived: 6,
        takeToken: 1,
      ),
    );
    await c.refreshLocalStorageUsage();
    live.writeAsBytesSync(List<int>.filled(8, 2), flush: true);
    final stats1 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - stats1, 1);

    c.handleRealtimeStateForTesting(const RealtimeStreamState());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final full0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - full0, 2,
        reason: 'transport end invalidates the live fast path');
    expect(c.localExportBytes, 12);
  });

  test('a path-set change during a live take falls back to a full pass',
      () async {
    final a = File(p.join(exports.path, '1783920041.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final live = File(p.join(exports.path, '1783920042.opus'))
      ..writeAsBytesSync(List<int>.filled(6, 2));
    final c = _controller()..exportedPaths = [a.path];
    await c.refreshLocalStorageUsage();
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: 1783920042,
        path: live.path,
        bytesReceived: 6,
        takeToken: 1,
      ),
    );
    await c.refreshLocalStorageUsage();

    final extra = File(p.join(exports.path, '1783920043.opus'))
      ..writeAsBytesSync(List<int>.filled(2, 4));
    c.exportedPaths = [a.path, live.path, extra.path];
    final full0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - full0, 3);
    expect(c.localExportBytes, 12);
  });

  test('disposing while a refresh is in flight never publishes a stale total',
      () async {
    final a = File(p.join(exports.path, '1783920051.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final b = File(p.join(exports.path, '1783920052.opus'))
      ..writeAsBytesSync(List<int>.filled(6, 2));
    final c = RecorderController(
      loadPersistedState: false,
      fileListQuietWindow: const Duration(milliseconds: 10),
      fileListRunTimeout: const Duration(milliseconds: 100),
    );
    c.exportedPaths = [a.path, b.path];

    final pending = c.refreshLocalStorageUsage();
    c.dispose();
    await pending;
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(c.localExportBytes, 0,
        reason: 'a disposed controller must not publish a late refresh');
  });
}
