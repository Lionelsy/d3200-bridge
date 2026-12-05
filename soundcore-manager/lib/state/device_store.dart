import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_paths.dart';
import '../protocol/models.dart';

typedef PersistedDeviceState = ({
  bool bound,
  ScannedDevice? device,
  DeviceInfoModel? info,
});

typedef PersistedDeviceLoader = Future<PersistedDeviceState> Function();

/// Disk persistence for last-known / bound D3200 so Device tab survives
/// app restart and BLE disconnect.
class DeviceStore {
  DeviceStore._();

  static const _fileName = 'bound_device.json';

  /// Test seam: isolates a test process from the developer's real device file.
  /// Null in production.
  @visibleForTesting
  static File? debugFileOverride;

  /// Test seam: replaces the final temp-file → target rename so a test can
  /// simulate a commit failure without relying on filesystem permissions.
  /// Null in production.
  @visibleForTesting
  static Future<void> Function(File temporary, String target)?
  debugCommitOverride;

  /// Distinguishes the temp files of concurrent saves in this process. The
  /// pid covers another process writing the same directory.
  static int _tempSequence = 0;

  static Future<File> _file() async {
    final override = debugFileOverride;
    if (override != null) return override;
    return AppPaths.documentsFile(_fileName);
  }

  /// Persist the bound/last-known device.
  ///
  /// [info] belongs to [device] only when [infoDeviceId] matches `device.id`.
  /// A mismatch is dropped instead of being written: a stale battery snapshot
  /// from device A must never be restored as device B's.
  static Future<void> save({
    required bool bound,
    ScannedDevice? device,
    DeviceInfoModel? info,
    String? infoDeviceId,
  }) async {
    try {
      final f = await _file();
      final map = <String, dynamic>{
        'bound': bound,
        'savedAt': DateTime.now().toIso8601String(),
      };
      if (device != null) {
        map['device'] = {
          'id': device.id,
          'name': device.name,
          'rssi': device.rssi,
          'advName': device.advName,
          'productCode': device.productCode,
          'serviceUuid': device.serviceUuid,
          'macAddress': device.macAddress,
          'deviceColor': device.deviceColor,
          'channelId': device.channelId,
          'isBoundAdvertised': device.isBoundAdvertised || bound,
          'isD3200': device.isD3200,
          'manufacturerMark': device.manufacturerMark,
        };
      }
      final infoBelongsToDevice =
          info != null &&
          device != null &&
          device.id.isNotEmpty &&
          infoDeviceId == device.id;
      if (infoBelongsToDevice) {
        map['infoDeviceId'] = device.id;
        map['info'] = {
          'serialNumber': info.serialNumber,
          'firmwareVersion': info.firmwareVersion,
          'battery': info.battery,
          'boxBattery': info.boxBattery,
          'boxMac': info.boxMac,
        };
      }
      await _writeAtomically(
        f,
        const JsonEncoder.withIndent('  ').convert(map),
      );
      debugPrint('[DeviceStore] saved bound=$bound id=${device?.id}');
    } catch (e) {
      debugPrint('[DeviceStore] save failed: $e');
    }
  }

  /// Replaces [target] with [contents] in one atomic step.
  ///
  /// The temp file lives in the target's directory (rename is only atomic
  /// within one filesystem) and carries a per-save unique name, so concurrent
  /// saves cannot overwrite each other's partial file. A failed write or
  /// rename leaves the previous snapshot untouched and deletes the temp file.
  static Future<void> _writeAtomically(File target, String contents) async {
    final temporary = File('${target.path}.tmp-$pid-${_tempSequence++}');
    try {
      await temporary.writeAsString(contents, flush: true);
      final commit = debugCommitOverride;
      if (commit != null) {
        await commit(temporary, target.path);
      } else {
        await temporary.rename(target.path);
      }
    } catch (_) {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {
        // Best effort: a leftover temp file must not mask the write error.
      }
      rethrow;
    }
  }

  static Future<PersistedDeviceState> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) {
        return (bound: false, device: null, info: null);
      }
      final map = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final bound = map['bound'] == true;
      ScannedDevice? device;
      final d = map['device'];
      if (d is Map) {
        device = ScannedDevice(
          id: '${d['id'] ?? ''}',
          name: '${d['name'] ?? 'soundcore Work'}',
          rssi: (d['rssi'] as num?)?.toInt() ?? -100,
          advName: d['advName'] as String?,
          productCode: d['productCode'] as String? ?? 'D3200',
          serviceUuid: d['serviceUuid'] as String?,
          macAddress: d['macAddress'] as String?,
          deviceColor: d['deviceColor'] as String?,
          channelId: d['channelId'] as String?,
          isBoundAdvertised: d['isBoundAdvertised'] == true || bound,
          isD3200: d['isD3200'] != false,
          manufacturerMark: d['manufacturerMark'] as String?,
        );
        if (device.id.isEmpty) device = null;
      }
      DeviceInfoModel? info;
      final i = map['info'];
      final infoDeviceId = map['infoDeviceId'];
      // Fail closed for old/mismatched files: without a matching
      // `infoDeviceId` the battery snapshot could belong to another device,
      // so drop it (one reconnect refreshes it).
      if (i is Map && device != null && infoDeviceId == device.id) {
        info = DeviceInfoModel(
          serialNumber: '${i['serialNumber'] ?? ''}',
          firmwareVersion: '${i['firmwareVersion'] ?? ''}',
          battery: (i['battery'] as num?)?.toInt(),
          boxBattery: (i['boxBattery'] as num?)?.toInt(),
          boxMac: '${i['boxMac'] ?? ''}',
        );
      }
      debugPrint(
        '[DeviceStore] loaded bound=$bound id=${device?.id} name=${device?.displayName}',
      );
      return (bound: bound, device: device, info: info);
    } catch (e) {
      debugPrint('[DeviceStore] load failed: $e');
      return (bound: false, device: null, info: null);
    }
  }

  static Future<void> clear() async {
    try {
      final f = await _file();
      if (await f.exists()) await f.delete();
      debugPrint('[DeviceStore] cleared');
    } catch (e) {
      debugPrint('[DeviceStore] clear failed: $e');
    }
  }
}
