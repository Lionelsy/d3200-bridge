import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;

RecorderController _controller() {
  final c = RecorderController(loadPersistedState: false);
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_storage_hot_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    dir = _root.exportsDir;
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('full refresh uses one synchronous stat per listed path and counts '
      'missing files as zero', () async {
    final a = File(p.join(dir.path, '1783917051.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final b = File(p.join(dir.path, '1783917052.opus'))
      ..writeAsBytesSync(List<int>.filled(6, 2));
    final missing = p.join(dir.path, '1783917053.opus');
    final c = _controller()..exportedPaths = [a.path, b.path, missing];
    var notifies = 0;
    c.addListener(() => notifies++);

    final stats0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();

    expect(c.localStorageStatCountForTesting - stats0, 3);
    expect(c.localExportCount, 3);
    expect(c.localExportBytes, 10);
    expect(notifies, greaterThan(0));
  });

  test('a live take refresh stats only the live path and uses the on-disk '
      'size for an exact incremental total', () async {
    final existing = File(p.join(dir.path, '1783917061.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final live = File(p.join(dir.path, '1783917062.opus'))
      ..writeAsBytesSync(List<int>.filled(6, 2));
    final c = _controller()..exportedPaths = [existing.path];
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 4);

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: 1783917062,
        path: live.path,
        bytesReceived: 6,
        takeToken: 1,
      ),
    );
    expect(c.exportedPaths, contains(live.path));

    // First refresh after the path was registered establishes the baseline
    // stat for the live file and the cached size for both paths.
    final full0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - full0, 2);
    expect(c.localExportBytes, 10);

    live.writeAsBytesSync(List<int>.filled(14, 3), flush: true);
    final stats0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - stats0, 1,
        reason: 'unchanged path set means only the live file is re-stat\'ed');
    expect(c.localExportBytes, 18);

    // A changed path set falls back to the full synchronous stat pass.
    final extra = File(p.join(dir.path, '1783917063.opus'))
      ..writeAsBytesSync(List<int>.filled(2, 4));
    c.exportedPaths = [existing.path, live.path, extra.path];
    final stats1 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - stats1, 3);
    expect(c.localExportBytes, 20);
  });

  test('a deleted live export still yields an exact total and ending the '
      'transport falls back to a full pass', () async {
    final existing = File(p.join(dir.path, '1783917071.opus'))
      ..writeAsBytesSync(List<int>.filled(4, 1));
    final live = File(p.join(dir.path, '1783917072.opus'))
      ..writeAsBytesSync(List<int>.filled(6, 2));
    final c = _controller()..exportedPaths = [existing.path, live.path];
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 10);

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: 1783917072,
        path: live.path,
        bytesReceived: 6,
        takeToken: 1,
      ),
    );
    await c.refreshLocalStorageUsage();
    live.deleteSync();
    await c.refreshLocalStorageUsage();
    expect(c.localExportBytes, 4,
        reason: 'a vanished live file is counted as zero, not as stale bytes');

    await Future<void>.delayed(const Duration(milliseconds: 30));
    c.handleRealtimeStateForTesting(const RealtimeStreamState());
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final stats0 = c.localStorageStatCountForTesting;
    await c.refreshLocalStorageUsage();
    expect(c.localStorageStatCountForTesting - stats0, 2,
        reason: 'the transport end clears the live fast path');
  });
}
