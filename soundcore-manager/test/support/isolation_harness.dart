import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'app_test_root.dart';

/// Cross-file isolation regression harness: two test files, one shared file id and one shared
/// settings shape, each running in its own `flutter test` process.
///
/// Before per-file isolation, every path resolver fell back to `systemTemp/AnkerRecorder` when
/// path_provider was unavailable, so two concurrent files both wrote
/// `exports/1700000102.opus` and `app_settings.json`. The second writer
/// overwrote the first, and `RealtimeBleStream._openSession` treated the
/// survivor as a resumed take (append offset > 0).
///
/// The two peer files are harmless when run alone: they prove every artifact
/// landed under their own explicit root. Set `ISOLATION_JOIN_TOKEN` to make them
/// rendezvous through a coordination directory under the real TMPDIR, so each
/// one can assert that the *other* process wrote the same names with different
/// bytes under a different root, while both roots still hold their own values.
const int sharedIsolationFileId = 1700000102;

/// Every persisted value differs between A and B, so a cross-file write is
/// visible byte-for-byte.
class IsolationPeerSpec {
  const IsolationPeerSpec({
    required this.name,
    required this.fill,
    required this.audioProfile,
    required this.autoRealtime,
    required this.autoDelete,
  });

  /// Coordination file prefix, e.g. `peerA`.
  final String name;

  /// Byte used for the 160 B export and the AES key material.
  final int fill;

  final String audioProfile;
  final bool autoRealtime;
  final bool autoDelete;

  List<int> get keyBytes => List<int>.filled(16, fill);

  List<int> get nonceBytes => List<int>.filled(8, (fill ^ 0xFF) & 0xFF);
}

const IsolationPeerSpec isolationPeerA = IsolationPeerSpec(
  name: 'peerA',
  fill: 0xA1,
  audioProfile: 'far',
  autoRealtime: true,
  autoDelete: true,
);

const IsolationPeerSpec isolationPeerB = IsolationPeerSpec(
  name: 'peerB',
  fill: 0x5C,
  audioProfile: 'close',
  autoRealtime: false,
  autoDelete: false,
);

/// The harness lives under `test/`, so a gate that collects every changed file
/// below `test/` can hand this file to `flutter test` directly. Keep it
/// loadable: this entry point asserts the fixture contract the two peer files
/// rely on (two distinguishable writers over one shared file id) instead of
/// failing with `Missing definition of main method`.
///
/// The peer files never call this `main`; importing a library does not run it.
void main() {
  test('the two isolation peers are distinguishable over one shared file id', () {
    expect(sharedIsolationFileId, greaterThan(0));
    expect(isolationPeerA.name, isNot(isolationPeerB.name));
    expect(isolationPeerA.fill, isNot(isolationPeerB.fill));
    expect(isolationPeerA.keyBytes, isNot(isolationPeerB.keyBytes));
    expect(isolationPeerA.nonceBytes, isNot(isolationPeerB.nonceBytes));
    expect(isolationPeerA.audioProfile, isNot(isolationPeerB.audioProfile));
    expect(isolationPeerA.autoRealtime, isNot(isolationPeerB.autoRealtime));
    expect(isolationPeerA.autoDelete, isNot(isolationPeerB.autoDelete));
  });
}

/// Runs one side of the isolation proof.
///
/// [testRoot] is optional on purpose: peer A installs an explicit root with
/// [installAppTestRoot], while peer B installs nothing and relies on
/// `test/flutter_test_config.dart`'s per-file fallback root. Both layers must
/// resolve every base into a *unique* root; running one of each concurrently
/// proves they compose and that a future file which forgets to install a root
/// is still isolated.
Future<void> runPeerIsolationScenario({
  AppTestRoot? testRoot,
  required IsolationPeerSpec self,
  required IsolationPeerSpec sibling,
}) async {
  expect(
    self.fill,
    isNot(sibling.fill),
    reason: 'the two peers must write distinguishable bytes',
  );
  expect(
    AppSettingsStore.debugFileOverride,
    isNull,
    reason: 'isolation peers must exercise AppPaths, not a file-level override',
  );

  final documents = await AppPaths.documentsDirectory();
  final support = await AppPaths.supportDirectory();
  final temporary = await AppPaths.temporaryDirectory();
  final rootPath = p.absolute(documents.path);
  final sharedTree = p.absolute(
    p.join(Directory.systemTemp.path, AppPaths.appDirName),
  );

  // Snapshot any pre-existing shared-tree leftovers (the original repro
  // seeds `exports/1700000102.opus`). The peers must ignore them and leave
  // every byte alone; a fresh TMPDIR has none and must stay absent.
  final sharedProbes = <(File, List<int>?)>[];
  for (final relative in [
    p.join(AppPaths.appDirName, 'exports', '$sharedIsolationFileId.opus'),
    p.join(AppPaths.appDirName, 'app_settings.json'),
    p.join(AppPaths.appDirName, 'realtime_file_keys.json'),
  ]) {
    final file = File(p.join(Directory.systemTemp.path, relative));
    sharedProbes.add((file, await _readBytesIfExists(file)));
  }

  // 1) Every base resolves into this test file's own root: Documents, Support
  // and Temp are all overridden by the same per-file root under `flutter test`.
  expect(p.equals(support.path, rootPath), isTrue);
  expect(p.equals(temporary.path, rootPath), isTrue);
  if (testRoot != null) {
    expect(p.equals(rootPath, testRoot.root.path), isTrue);
  } else {
    expect(
      AppPaths.debugRootOverride,
      isNull,
      reason: 'the fallback peer must not install an explicit root',
    );
    final fallback = AppPaths.debugFallbackRoot;
    expect(
      fallback,
      isNotNull,
      reason: 'flutter_test_config.dart must install a per-file fallback root',
    );
    expect(p.equals(rootPath, fallback!.path), isTrue);
  }
  expect(
    p.equals(rootPath, sharedTree),
    isFalse,
    reason: 'the shared systemTemp/AnkerRecorder tree is the isolation bug',
  );
  expect(
    p.isWithin(sharedTree, rootPath),
    isFalse,
    reason: 'the per-file root must not live inside the shared tree',
  );

  // 2) Write the exact artifacts the old shared tree collapsed on: a 160 B
  // `<fileId>.opus` (one realtime frame), the per-file AES material and the
  // settings file.
  final payload = List<int>.filled(160, self.fill);
  final exportDir = await AppPaths.ensureExportsDirectory();
  expect(
    p.equals(exportDir.path, p.join(rootPath, AppPaths.appDirName, 'exports')),
    isTrue,
  );
  final exportFile = File(p.join(exportDir.path, '$sharedIsolationFileId.opus'));
  final settingsFile = await AppPaths.documentsFile('app_settings.json');
  final keysFile = await AppPaths.supportFile('realtime_file_keys.json');
  expect(isInsideAppTestRoot(exportFile.path), isTrue);
  expect(isInsideAppTestRoot(settingsFile.path), isTrue);
  expect(isInsideAppTestRoot(keysFile.path), isTrue);
  await exportFile.writeAsBytes(payload, flush: true);

  final keyBytes = self.keyBytes;
  final nonceBytes = self.nonceBytes;
  final keyStore = RealtimeFileKeyStore();
  await keyStore.write(
    '$sharedIsolationFileId',
    FileDecryptMaterial(
      key: Uint8List.fromList(keyBytes),
      nonce: Uint8List.fromList(nonceBytes),
    ),
  );

  await AppSettingsStore.save(
    AppSettings(
      autoRealtime: self.autoRealtime,
      audioProfile: self.audioProfile,
      autoDeleteDeviceRecordings: self.autoDelete,
      pendingDeviceDeletes: const [sharedIsolationFileId],
    ),
  );

  // 3) Read everything back through the production APIs before any rendezvous.
  expect(await exportFile.readAsBytes(), payload);
  final savedSettings = await AppSettingsStore.load();
  expect(savedSettings.audioProfile, self.audioProfile);
  expect(savedSettings.autoRealtime, self.autoRealtime);
  expect(savedSettings.autoDeleteDeviceRecordings, self.autoDelete);
  expect(savedSettings.pendingDeviceDeletes, [sharedIsolationFileId]);

  final savedKey = await keyStore.read('$sharedIsolationFileId');
  expect(savedKey, isNotNull);
  expect(savedKey!.key, keyBytes);
  expect(savedKey.nonce, nonceBytes);

  expect(p.isWithin(rootPath, settingsFile.path), isTrue);
  expect(p.isWithin(rootPath, keysFile.path), isTrue);
  expect(await settingsFile.exists(), isTrue);
  expect(await keysFile.exists(), isTrue);

  // Without the explicit rendezvous token the file still proves local
  // isolation; the cross-process proof is opt-in so a single-file run never
  // blocks waiting for a sibling that is not running.
  await _expectSharedTreeUntouched(sharedProbes, sharedTree: sharedTree);
  final runToken = Platform.environment['ISOLATION_JOIN_TOKEN']?.trim() ?? '';
  if (runToken.isEmpty) return;

  final coordination = Directory(
    p.join(Directory.systemTemp.path, 'anker_isolation_${_safeToken(runToken)}'),
  );
  await coordination.create(recursive: true);
  final readyFile = File(p.join(coordination.path, '${self.name}.ready.json'));
  final siblingReadyFile = File(
    p.join(coordination.path, '${sibling.name}.ready.json'),
  );
  final verifiedFile = File(
    p.join(coordination.path, '${self.name}.verified.json'),
  );
  final siblingVerifiedFile = File(
    p.join(coordination.path, '${sibling.name}.verified.json'),
  );

  // Phase 1: announce this process's root and values.
  await _writeJsonAtomic(readyFile, {
    'name': self.name,
    'pid': pid,
    'root': rootPath,
    'fileId': sharedIsolationFileId,
    'exportLength': payload.length,
    'exportFill': self.fill,
    'audioProfile': self.audioProfile,
    'autoRealtime': self.autoRealtime,
    'autoDelete': self.autoDelete,
    'keyHex': _hex(keyBytes),
    'nonceHex': _hex(nonceBytes),
  });

  final siblingReady = await _waitForJson(
    siblingReadyFile,
    label: '${self.name} waiting for ${sibling.name} ready',
    timeout: const Duration(seconds: 60),
  );

  expect(siblingReady['name'], sibling.name);
  expect(
    siblingReady['pid'],
    isNot(pid),
    reason: 'the two peer files must run in separate test processes',
  );
  final siblingRoot = p.absolute(siblingReady['root'] as String);
  expect(p.equals(siblingRoot, rootPath), isFalse);
  expect(p.isWithin(rootPath, siblingRoot), isFalse);
  expect(p.isWithin(siblingRoot, rootPath), isFalse);

  // Phase 2: both writers are alive and have written the same names. Nothing
  // of ours may have changed, and the sibling's values must still be intact
  // under its own root.
  expect(
    await exportFile.readAsBytes(),
    payload,
    reason: '${sibling.name} must not overwrite ${self.name}\'s export',
  );
  final ownSettingsAfter = await AppSettingsStore.load();
  expect(ownSettingsAfter.audioProfile, self.audioProfile);
  expect(ownSettingsAfter.autoRealtime, self.autoRealtime);
  expect(ownSettingsAfter.autoDeleteDeviceRecordings, self.autoDelete);
  expect(ownSettingsAfter.pendingDeviceDeletes, [sharedIsolationFileId]);
  final ownKeyAfter = await keyStore.read('$sharedIsolationFileId');
  expect(ownKeyAfter, isNotNull);
  expect(ownKeyAfter!.key, keyBytes);

  final siblingExport = File(
    p.join(
      siblingRoot,
      AppPaths.appDirName,
      'exports',
      '$sharedIsolationFileId.opus',
    ),
  );
  expect(
    await siblingExport.exists(),
    isTrue,
    reason: '${sibling.name} export must survive under its own root',
  );
  final siblingBytes = await siblingExport.readAsBytes();
  expect(siblingBytes.length, payload.length);
  expect(
    siblingBytes.every((byte) => byte == sibling.fill),
    isTrue,
    reason: '${sibling.name} export was overwritten by ${self.name}',
  );
  expect(
    siblingBytes.any((byte) => byte == self.fill),
    isFalse,
    reason: '${self.name} bytes leaked into ${sibling.name}\'s export',
  );

  final siblingSettingsFile = File(
    p.join(siblingRoot, AppPaths.appDirName, 'app_settings.json'),
  );
  expect(await siblingSettingsFile.exists(), isTrue);
  final siblingSettings = jsonDecode(
    await siblingSettingsFile.readAsString(),
  ) as Map<String, dynamic>;
  expect(siblingSettings['audioProfile'], sibling.audioProfile);
  expect(siblingSettings['autoRealtime'], sibling.autoRealtime);
  expect(siblingSettings['autoDeleteDeviceRecordings'], sibling.autoDelete);
  expect(siblingSettings['pendingDeviceDeletes'], [sharedIsolationFileId]);

  final siblingKeysFile = File(
    p.join(siblingRoot, AppPaths.appDirName, 'realtime_file_keys.json'),
  );
  expect(await siblingKeysFile.exists(), isTrue);
  final siblingKeys =
      jsonDecode(await siblingKeysFile.readAsString()) as Map<String, dynamic>;
  final siblingEntry = siblingKeys['$sharedIsolationFileId'] as Map<String, dynamic>;
  expect(siblingEntry['key'], _hex(sibling.keyBytes));
  expect(siblingEntry['nonce'], _hex(sibling.nonceBytes));

  final ownSettings =
      jsonDecode(await settingsFile.readAsString()) as Map<String, dynamic>;
  expect(ownSettings['audioProfile'], self.audioProfile);
  expect(ownSettings['autoRealtime'], self.autoRealtime);
  final ownKeys =
      jsonDecode(await keysFile.readAsString()) as Map<String, dynamic>;
  final ownEntry = ownKeys['$sharedIsolationFileId'] as Map<String, dynamic>;
  expect(ownEntry['key'], _hex(keyBytes));

  // Phase 3: both sides verified the other's values; only now may a teardown
  // delete a root.
  await _writeJsonAtomic(verifiedFile, {
    'name': self.name,
    'ok': true,
    'pid': pid,
    'root': rootPath,
    'siblingRoot': siblingRoot,
    'fileId': sharedIsolationFileId,
    'exportFill': self.fill,
    'siblingExportFill': sibling.fill,
  });

  final siblingVerified = await _waitForJson(
    siblingVerifiedFile,
    label: '${self.name} waiting for ${sibling.name} verified',
    timeout: const Duration(seconds: 60),
  );
  expect(siblingVerified['ok'], isTrue);
  expect(siblingVerified['name'], sibling.name);
  expect(siblingVerified['root'], siblingRoot);
  expect(siblingVerified['siblingRoot'], rootPath);
  expect(siblingVerified['exportFill'], sibling.fill);
  expect(siblingVerified['siblingExportFill'], self.fill);

  // The rendezvous runs in a fresh TMPDIR with only these two files; neither
  // may recreate the shared tree the bug used. A pre-seeded proof run must
  // leave every shared byte untouched.
  await _expectSharedTreeUntouched(sharedProbes, sharedTree: sharedTree);
}

Future<List<int>?> _readBytesIfExists(File file) async {
  if (!await file.exists()) return null;
  return file.readAsBytes();
}

Future<void> _expectSharedTreeUntouched(
  List<(File, List<int>?)> probes, {
  required String sharedTree,
}) async {
  final existedBefore = probes.any((probe) => probe.$2 != null);
  for (final (file, before) in probes) {
    if (before == null) {
      expect(
        await file.exists(),
        isFalse,
        reason: 'an isolation peer created ${file.path} outside its own root',
      );
      continue;
    }
    expect(
      await file.exists(),
      isTrue,
      reason: 'an isolation peer deleted the pre-existing ${file.path}',
    );
    expect(
      await file.readAsBytes(),
      before,
      reason: 'an isolation peer wrote into the pre-existing ${file.path}',
    );
  }
  if (!existedBefore) {
    expect(
      await Directory(sharedTree).exists(),
      isFalse,
      reason: 'an isolation peer recreated $sharedTree',
    );
  }
}

Future<void> _writeJsonAtomic(File target, Map<String, Object?> value) async {
  await target.parent.create(recursive: true);
  final temporary = File('${target.path}.tmp-$pid');
  await temporary.writeAsString(jsonEncode(value), flush: true);
  await temporary.rename(target.path);
}

Future<Map<String, dynamic>> _waitForJson(
  File file, {
  required String label,
  required Duration timeout,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    try {
      if (await file.exists()) {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, dynamic>) return decoded;
      }
    } catch (_) {
      // Atomic rename makes a partial read unlikely; retry if it happens.
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('isolation $label: timed out after ${timeout.inSeconds}s for ${file.path}');
}

String _safeToken(String raw) =>
    raw.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
