import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'app_paths.dart';

/// The network state that existed before the app joined the device hotspot.
enum WifiPreviousKind { named, unnamed, none, unknown }

/// Previous-network snapshot stored in the hotspot session journal.
@immutable
class WifiPreviousNetwork {
  const WifiPreviousNetwork.named(String this.ssid)
    : kind = WifiPreviousKind.named;
  const WifiPreviousNetwork.unnamed()
    : kind = WifiPreviousKind.unnamed,
      ssid = null;
  const WifiPreviousNetwork.none()
    : kind = WifiPreviousKind.none,
      ssid = null;
  const WifiPreviousNetwork.unknown()
    : kind = WifiPreviousKind.unknown,
      ssid = null;

  final WifiPreviousKind kind;
  final String? ssid;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.name,
    if (ssid != null) 'ssid': ssid,
  };

  static WifiPreviousNetwork? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final rawKind = raw['kind'];
    if (rawKind is! String) return null;
    switch (rawKind) {
      case 'named':
        final ssid = raw['ssid'];
        if (ssid is! String || ssid.isEmpty) return null;
        return WifiPreviousNetwork.named(ssid);
      case 'unnamed':
        return const WifiPreviousNetwork.unnamed();
      case 'none':
        return const WifiPreviousNetwork.none();
      case 'unknown':
        return const WifiPreviousNetwork.unknown();
      default:
        return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is WifiPreviousNetwork && other.kind == kind && other.ssid == ssid;

  @override
  int get hashCode => Object.hash(kind, ssid);
}

/// The interrupted hotspot session persisted across crashes.
///
/// Deliberately never stores the hotspot password or any other credential.
@immutable
class WifiHotspotSessionRecord {
  const WifiHotspotSessionRecord({
    required this.targetSsid,
    required this.deviceIp,
    required this.previous,
    required this.phase,
    required this.startedAt,
  });

  static const int schemaVersion = 1;

  final String targetSsid;
  final String deviceIp;
  final WifiPreviousNetwork previous;
  final String phase;
  final DateTime startedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'version': schemaVersion,
    'targetSsid': targetSsid,
    'deviceIp': deviceIp,
    'previous': previous.toJson(),
    'phase': phase,
    'startedAt': startedAt.toUtc().toIso8601String(),
  };

  static WifiHotspotSessionRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    // A journal that contains a credential key is corrupt even when its value
    // is null: this file must never carry a password in any form.
    if (raw.containsKey('password')) return null;
    if (raw['version'] != schemaVersion) return null;
    final targetSsid = raw['targetSsid'];
    final deviceIp = raw['deviceIp'];
    final phase = raw['phase'];
    final startedAtRaw = raw['startedAt'];
    if (targetSsid is! String || targetSsid.isEmpty) return null;
    if (deviceIp is! String || deviceIp.isEmpty) return null;
    final parsedIp = InternetAddress.tryParse(deviceIp);
    if (parsedIp == null || parsedIp.type != InternetAddressType.IPv4) {
      return null;
    }
    if (phase is! String || phase.isEmpty) return null;
    if (startedAtRaw is! String) return null;
    final startedAt = DateTime.tryParse(startedAtRaw);
    if (startedAt == null) return null;
    final previous = WifiPreviousNetwork.fromJson(raw['previous']);
    if (previous == null) return null;
    return WifiHotspotSessionRecord(
      targetSsid: targetSsid,
      deviceIp: deviceIp,
      previous: previous,
      phase: phase,
      startedAt: startedAt,
    );
  }
}

enum WifiHotspotJournalState { missing, valid, corrupt }

@immutable
class WifiHotspotJournalLoad {
  const WifiHotspotJournalLoad._(this.state, this.record);

  const WifiHotspotJournalLoad.missing()
    : this._(WifiHotspotJournalState.missing, null);

  const WifiHotspotJournalLoad.valid(WifiHotspotSessionRecord record)
    : this._(WifiHotspotJournalState.valid, record);

  const WifiHotspotJournalLoad.corrupt()
    : this._(WifiHotspotJournalState.corrupt, null);

  final WifiHotspotJournalState state;
  final WifiHotspotSessionRecord? record;
}

/// Atomic file store for the interrupted hotspot session journal.
///
/// `<support>/AnkerRecorder/wifi_hotspot_session.json`. A missing file means no
/// interrupted session; any unreadable or malformed file is reported as
/// [WifiHotspotJournalState.corrupt] so recovery can perform one fail-safe
/// disconnect.
class WifiHotspotSessionJournalStore {
  WifiHotspotSessionJournalStore({Future<File> Function()? resolveFile})
    : _resolveFile = resolveFile ?? AppPaths.hotspotSessionJournalFile;

  static const String fileName = 'wifi_hotspot_session.json';

  final Future<File> Function() _resolveFile;
  Future<void> _tail = Future<void>.value();

  Future<WifiHotspotJournalLoad> load() async {
    await _tail;
    File file;
    try {
      file = await _resolveFile();
    } catch (e) {
      debugPrint('[WifiHotspot] journal resolve failed: ${e.runtimeType}');
      return const WifiHotspotJournalLoad.corrupt();
    }
    FileSystemEntityType type;
    try {
      type = await FileSystemEntity.type(file.path, followLinks: false);
    } catch (e) {
      debugPrint('[WifiHotspot] journal stat failed: ${e.runtimeType}');
      return const WifiHotspotJournalLoad.corrupt();
    }
    if (type == FileSystemEntityType.notFound) {
      return const WifiHotspotJournalLoad.missing();
    }
    if (type != FileSystemEntityType.file) {
      return const WifiHotspotJournalLoad.corrupt();
    }
    try {
      final raw = await file.readAsString();
      final record = WifiHotspotSessionRecord.fromJson(jsonDecode(raw));
      if (record == null) return const WifiHotspotJournalLoad.corrupt();
      return WifiHotspotJournalLoad.valid(record);
    } catch (e) {
      debugPrint('[WifiHotspot] journal parse failed: ${e.runtimeType}');
      return const WifiHotspotJournalLoad.corrupt();
    }
  }

  Future<void> write(WifiHotspotSessionRecord record) {
    final next = _tail.then((_) => _writeNow(record));
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> _writeNow(WifiHotspotSessionRecord record) async {
    final file = await _resolveFile();
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    try {
      await tmp.writeAsString(jsonEncode(record.toJson()), flush: true);
      await tmp.rename(file.path);
    } catch (e) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      debugPrint('[WifiHotspot] journal write failed: ${e.runtimeType}');
      rethrow;
    }
  }

  Future<void> clear() {
    final next = _tail.then((_) => _clearNow());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> _clearNow() async {
    try {
      final file = await _resolveFile();
      if (await file.exists()) await file.delete();
    } catch (e) {
      debugPrint('[WifiHotspot] journal clear failed: ${e.runtimeType}');
    }
  }

  Future<void> clearTempSibling() {
    final next = _tail.then((_) => _clearTempSiblingNow());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> _clearTempSiblingNow() async {
    try {
      final file = await _resolveFile();
      final tmp = File('${file.path}.tmp');
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {}
  }
}
