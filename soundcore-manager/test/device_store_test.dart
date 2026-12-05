// R10 M1: `bound_device.json` may only carry a battery snapshot for the
// device that produced it. These are direct DeviceStore tests (no BLE): the
// file seam keeps the developer's real Documents folder untouched.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;
  late File file;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('anker_device_store_');
    file = File(p.join(dir.path, 'bound_device.json'));
  });

  setUp(() async {
    DeviceStore.debugFileOverride = file;
    for (final entity in await dir.list().toList()) {
      if (p.basename(entity.path).contains('.tmp-')) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    }
    if (await file.exists()) await file.delete();
  });

  tearDownAll(() async {
    DeviceStore.debugFileOverride = null;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  ScannedDevice device(String id, {String name = 'soundcore Work'}) =>
      ScannedDevice(id: id, name: name, rssi: -45);

  DeviceInfoModel battery(
    int mic, {
    int? box = 80,
    String boxMac = 'AA:BB:CC:DD:EE:FF',
  }) => DeviceInfoModel(
    battery: mic,
    boxBattery: box,
    boxMac: boxMac,
    serialNumber: 'SN-$mic',
    firmwareVersion: '04.92',
  );

  Future<Map<String, dynamic>> readRaw() async =>
      jsonDecode(await file.readAsString()) as Map<String, dynamic>;

  Future<List<FileSystemEntity>> tempLeftovers() async {
    final entries = await dir.list().toList();
    return entries.where((e) => p.basename(e.path).contains('.tmp-')).toList();
  }

  test('matching info is persisted with its owner and restored', () async {
    await DeviceStore.save(
      bound: true,
      device: device('A'),
      info: battery(90),
      infoDeviceId: 'A',
    );

    final raw = await readRaw();
    expect(raw['bound'], isTrue);
    expect((raw['device'] as Map)['id'], 'A');
    expect(raw['infoDeviceId'], 'A');
    expect((raw['info'] as Map)['battery'], 90);

    final loaded = await DeviceStore.load();
    expect(loaded.bound, isTrue);
    expect(loaded.device?.id, 'A');
    expect(loaded.info?.battery, 90);
    expect(loaded.info?.boxBattery, 80);
    expect(loaded.info?.boxMac, 'AA:BB:CC:DD:EE:FF');
  });

  test('info for a different device is dropped on save', () async {
    await DeviceStore.save(
      bound: true,
      device: device('B'),
      info: battery(11),
      infoDeviceId: 'A',
    );

    final raw = await readRaw();
    expect((raw['device'] as Map)['id'], 'B');
    expect(raw.containsKey('info'), isFalse);
    expect(raw.containsKey('infoDeviceId'), isFalse);

    final loaded = await DeviceStore.load();
    expect(loaded.device?.id, 'B');
    expect(loaded.info, isNull, reason: 'A battery must not become B battery');
  });

  test('info without an owner is dropped', () async {
    await DeviceStore.save(bound: true, device: device('B'), info: battery(11));

    final raw = await readRaw();
    expect(raw.containsKey('info'), isFalse);
    expect(raw.containsKey('infoDeviceId'), isFalse);
    expect((await DeviceStore.load()).info, isNull);
  });

  test('no device means no info marker even when info is supplied', () async {
    await DeviceStore.save(bound: false, info: battery(55), infoDeviceId: 'A');

    final raw = await readRaw();
    expect(raw['bound'], isFalse);
    expect(raw.containsKey('device'), isFalse);
    expect(raw.containsKey('info'), isFalse);
    expect(raw.containsKey('infoDeviceId'), isFalse);
  });

  test('a legacy file without infoDeviceId loses the stale battery', () async {
    // Written by an R9 build: device B plus device A's battery, no owner tag.
    await file.writeAsString(
      jsonEncode(<String, dynamic>{
        'bound': true,
        'savedAt': '2026-11-01T00:00:00.000Z',
        'device': <String, dynamic>{
          'id': 'B',
          'name': 'soundcore Work',
          'rssi': -60,
          'productCode': 'D3200',
          'isD3200': true,
        },
        'info': <String, dynamic>{
          'serialNumber': 'SN-A',
          'firmwareVersion': '04.92',
          'battery': 11,
          'boxBattery': 22,
          'boxMac': 'AA:BB:CC:DD:EE:FF',
        },
      }),
    );

    final loaded = await DeviceStore.load();
    expect(loaded.bound, isTrue);
    expect(loaded.device?.id, 'B');
    expect(
      loaded.info,
      isNull,
      reason: 'without an owner marker the battery cannot be trusted',
    );
  });

  test('a mismatched infoDeviceId is discarded on load', () async {
    await file.writeAsString(
      jsonEncode(<String, dynamic>{
        'bound': true,
        'device': <String, dynamic>{
          'id': 'B',
          'name': 'soundcore Work',
          'rssi': -60,
        },
        'infoDeviceId': 'A',
        'info': <String, dynamic>{'battery': 33},
      }),
    );

    final loaded = await DeviceStore.load();
    expect(loaded.device?.id, 'B');
    expect(loaded.info, isNull);
  });

  test('concurrent saves leave one complete JSON document', () async {
    final ids = <String>[for (var i = 0; i < 32; i++) 'D$i'];
    // No await between saves: every call writes its own temp file and commits
    // with rename, so the target can never hold a partial/interleaved write.
    // Ordering between concurrent saves is owned by the controller's
    // LatestWriteQueue (see menu_bar_controller_test R14), not by DeviceStore,
    // so this test asserts atomicity only.
    await Future.wait([
      for (final id in ids) DeviceStore.save(bound: true, device: device(id)),
    ]);

    final raw = await readRaw(); // Throws if the file is half-written.
    expect(ids, contains((raw['device'] as Map)['id']));
    expect(await tempLeftovers(), isEmpty);
  });

  test(
    'a failed commit keeps the previous snapshot and removes the temp',
    () async {
      await DeviceStore.save(
        bound: true,
        device: device('A'),
        info: battery(90),
        infoDeviceId: 'A',
      );
      final before = await file.readAsString();

      // Record what the commit hook sees instead of asserting inside it:
      // `_writeAtomically` catches every error — including a TestFailure —
      // deletes the temp and rethrows, and `save` then only debugPrints it.
      // An `expect` in this callback could never fail the test.
      var tempExisted = false;
      String? tempPath;
      String? tempContents;
      String? commitTarget;
      DeviceStore.debugCommitOverride = (temporary, target) async {
        tempPath = temporary.path;
        tempExisted = await temporary.exists();
        if (tempExisted) tempContents = await temporary.readAsString();
        commitTarget = target;
        throw FileSystemException('rename refused', target);
      };
      addTearDown(() => DeviceStore.debugCommitOverride = null);

      await DeviceStore.save(bound: true, device: device('B'));

      expect(commitTarget, file.path);
      expect(
        tempExisted,
        isTrue,
        reason: 'the complete temp file exists before the commit',
      );
      expect(tempPath, isNotNull);
      final pendingPath = tempPath!;
      expect(
        p.dirname(pendingPath),
        dir.path,
        reason: 'the temp must live beside the target for an atomic rename',
      );
      expect(
        p.basename(pendingPath),
        startsWith('${p.basename(file.path)}.tmp-'),
      );
      final pending = jsonDecode(tempContents!) as Map<String, dynamic>;
      expect((pending['device'] as Map)['id'], 'B');
      expect(pending['bound'], isTrue);

      expect(await file.readAsString(), before);
      expect(await tempLeftovers(), isEmpty);
      final loaded = await DeviceStore.load();
      expect(loaded.device?.id, 'A');
      expect(loaded.info?.battery, 90);
    },
  );

  test('clear removes the persisted file', () async {
    await DeviceStore.save(
      bound: true,
      device: device('A'),
      info: battery(90),
      infoDeviceId: 'A',
    );
    expect(await file.exists(), isTrue);

    await DeviceStore.clear();
    expect(await file.exists(), isFalse);
    expect((await DeviceStore.load()).device, isNull);
  });
}
