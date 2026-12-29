import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/app_log.dart';
import '../platform/app_paths.dart';
import 'export_catalog.dart';

/// Where a locally recorded export came from.
enum ExportOrigin { live, ble, wifi, legacy }

/// The role a local export file plays for its recording.
enum ExportFileRole { opus, wav, raw }

final RegExp _hex32 = RegExp(r'^[0-9a-f]{32}$');

/// Provenance of one local export file at the moment it was verified.
///
/// [identity] names the recording generation of [fileId] (`0` = legacy /
/// unrecorded); [sourceVersion] and [sourceBytes] describe the `.opus` version
/// the file was derived from or is; [bytes], [modifiedUs], [changedUs] and
/// [sampleDigest] let a later check tell the verified file from another file
/// of the same length at the same path.
class ExportProvenanceRecord {
  const ExportProvenanceRecord({
    required this.path,
    required this.fileId,
    required this.role,
    required this.identity,
    required this.sourceVersion,
    required this.sourceBytes,
    required this.deviceId,
    required this.origin,
    required this.bytes,
    required this.modifiedUs,
    required this.changedUs,
    required this.sampleDigest,
    required this.liveToken,
  });

  final String path;
  final int fileId;
  final ExportFileRole role;
  final int identity;
  final int sourceVersion;
  final int sourceBytes;
  final String? deviceId;
  final ExportOrigin origin;
  final int bytes;
  final int modifiedUs;
  final int changedUs;
  final String sampleDigest;
  final int? liveToken;

  Map<String, Object?> toJson() => <String, Object?>{
        'path': path,
        'fileId': fileId,
        'role': role.name,
        'origin': origin.name,
        'identity': identity,
        'sourceVersion': sourceVersion,
        'sourceBytes': sourceBytes,
        'deviceId': deviceId,
        'bytes': bytes,
        'modifiedUs': modifiedUs,
        'changedUs': changedUs,
        'sampleDigest': sampleDigest,
        'liveToken': liveToken,
      };

  static ExportProvenanceRecord? _fromJson(Object? json) {
    if (json is! Map) return null;
    final map = json.cast<String, Object?>();
    final path = map['path'];
    final fileId = map['fileId'];
    final roleName = map['role'];
    final identity = map['identity'];
    final sourceVersion = map['sourceVersion'];
    final sourceBytes = map['sourceBytes'];
    final rawDeviceId = map['deviceId'];
    final originName = map['origin'];
    final bytes = map['bytes'];
    final modifiedUs = map['modifiedUs'];
    final changedUs = map['changedUs'];
    final sampleDigest = map['sampleDigest'];
    final rawLiveToken = map['liveToken'];
    if (path is! String || path.isEmpty) return null;
    if (fileId is! int || fileId < 0) return null;
    if (roleName is! String) return null;
    ExportFileRole? role;
    for (final value in ExportFileRole.values) {
      if (value.name == roleName) role = value;
    }
    if (role == null) return null;
    if (identity is! int || identity < 0) return null;
    if (sourceVersion is! int || sourceVersion < 1) return null;
    if (sourceBytes is! int || sourceBytes <= 0) return null;
    String? deviceId;
    if (rawDeviceId != null) {
      if (rawDeviceId is! String) return null;
      deviceId = rawDeviceId;
    }
    if (originName is! String) return null;
    ExportOrigin? origin;
    for (final value in ExportOrigin.values) {
      if (value.name == originName) origin = value;
    }
    if (origin == null) return null;
    if (bytes is! int || bytes <= 0) return null;
    if (modifiedUs is! int || changedUs is! int) return null;
    if (sampleDigest is! String) return null;
    int? liveToken;
    if (rawLiveToken != null) {
      if (rawLiveToken is! int) return null;
      liveToken = rawLiveToken;
    }
    final uncheckpointed = modifiedUs == 0 && changedUs == 0;
    if (uncheckpointed) {
      if (sampleDigest.isNotEmpty && !_hex32.hasMatch(sampleDigest)) {
        return null;
      }
    } else if (!_hex32.hasMatch(sampleDigest)) {
      return null;
    }
    return ExportProvenanceRecord(
      path: path,
      fileId: fileId,
      role: role,
      identity: identity,
      sourceVersion: sourceVersion,
      sourceBytes: sourceBytes,
      deviceId: deviceId,
      origin: origin,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
      liveToken: liveToken,
    );
  }

  static const Object _keep = Object();

  ExportProvenanceRecord _copyWith({
    Object? path = _keep,
    Object? identity = _keep,
    Object? sourceVersion = _keep,
    Object? sourceBytes = _keep,
    Object? deviceId = _keep,
    Object? origin = _keep,
    Object? bytes = _keep,
    Object? modifiedUs = _keep,
    Object? changedUs = _keep,
    Object? sampleDigest = _keep,
    Object? liveToken = _keep,
  }) {
    return ExportProvenanceRecord(
      path: identical(path, _keep) ? this.path : path as String,
      fileId: fileId,
      role: role,
      identity: identical(identity, _keep) ? this.identity : identity as int,
      sourceVersion: identical(sourceVersion, _keep)
          ? this.sourceVersion
          : sourceVersion as int,
      sourceBytes: identical(sourceBytes, _keep)
          ? this.sourceBytes
          : sourceBytes as int,
      deviceId: identical(deviceId, _keep)
          ? this.deviceId
          : deviceId as String?,
      origin: identical(origin, _keep) ? this.origin : origin as ExportOrigin,
      bytes: identical(bytes, _keep) ? this.bytes : bytes as int,
      modifiedUs: identical(modifiedUs, _keep)
          ? this.modifiedUs
          : modifiedUs as int,
      changedUs: identical(changedUs, _keep)
          ? this.changedUs
          : changedUs as int,
      sampleDigest: identical(sampleDigest, _keep)
          ? this.sampleDigest
          : sampleDigest as String,
      liveToken: identical(liveToken, _keep)
          ? this.liveToken
          : liveToken as int?,
    );
  }
}

/// Rejects arguments that could not yield a schema-valid record before any
/// state is touched, so a bad caller never leaves an unloadable index behind.
void _validateShape({
  required int bytes,
  required int sourceVersion,
  required int sourceBytes,
  required int identity,
  required int modifiedUs,
  required int changedUs,
  required String sampleDigest,
}) {
  if (bytes <= 0) {
    throw ArgumentError.value(bytes, 'bytes', 'must be positive');
  }
  if (sourceVersion < 1) {
    throw ArgumentError.value(sourceVersion, 'sourceVersion', 'must be >= 1');
  }
  if (sourceBytes <= 0) {
    throw ArgumentError.value(sourceBytes, 'sourceBytes', 'must be positive');
  }
  if (identity < 0) {
    throw ArgumentError.value(identity, 'identity', 'must not be negative');
  }
  final uncheckpointed = modifiedUs == 0 && changedUs == 0;
  if (uncheckpointed) {
    if (sampleDigest.isNotEmpty && !_hex32.hasMatch(sampleDigest)) {
      throw ArgumentError.value(
        sampleDigest,
        'sampleDigest',
        'must be 32 lowercase hex digits or empty for an uncheckpointed record',
      );
    }
  } else if (!_hex32.hasMatch(sampleDigest)) {
    throw ArgumentError.value(
      sampleDigest,
      'sampleDigest',
      'must be 32 lowercase hex digits',
    );
  }
}

/// Persistent provenance of local export files.
///
/// The index is the single source of truth for which recording a file belongs
/// to (source device, identity generation, source version and byte count) and
/// for the file facts that let a later session distinguish a verified file
/// from another file of the same length at the same path.
///
/// Memory is authoritative; disk persistence is best-effort, serialized and
/// atomic (temp file + `.bak` + rename). A load that finds only damaged or
/// unsupported candidates fails closed (empty index, [loadFailed]) and never
/// overwrites those files in this process; readable candidates that are
/// definitely invalid for this schema are moved aside to `<path>.corrupt[.n]`
/// before the failed load returns so the next launch starts clean.
class ExportProvenanceIndex {
  ExportProvenanceIndex({this.enabled = false, Object? debugFile}) {
    if (debugFile is File) {
      this.debugFile = debugFile;
    } else if (debugFile is String) {
      this.debugFile = File(debugFile);
    } else if (debugFile != null) {
      throw ArgumentError.value(
        debugFile,
        'debugFile',
        'expected a File or a path',
      );
    }
    if (enabled) _active.add(this);
  }

  /// Test injection: use this file instead of the real Support location.
  @visibleForTesting
  static File? debugFileOverride;

  static const int schemaVersion = 1;
  static const int legacyIdentity = 0;

  static final Set<ExportProvenanceIndex> _active = <ExportProvenanceIndex>{};

  final bool enabled;

  /// Test injection: use this file instead of the real Support location.
  File? debugFile;

  final Map<String, ExportProvenanceRecord> _records =
      <String, ExportProvenanceRecord>{};

  // Lookups derived from [_records]. Every mutation of the table goes through
  // the private helpers below so these can never drift from it.
  final Map<int, Map<String, ExportProvenanceRecord>> _byFileId =
      <int, Map<String, ExportProvenanceRecord>>{};
  final Map<String, int> _deviceIdCounts = <String, int>{};
  int _maxIdentity = 0;
  bool _maxIdentityDirty = false;

  bool _loaded = false;
  bool _loadFailed = false;
  bool _loadedFromBackup = false;
  int _nextIdentity = 1;
  int _revision = 0;
  int _writtenRevision = 0;
  bool _writing = false;
  bool _dirty = false;
  Future<void> _writeChain = Future<void>.value();

  bool get isLoaded => _loaded || !enabled;

  /// True when the initial read could not be trusted. The index stays usable
  /// in memory, but this process never writes over the unreadable files.
  bool get loadFailed => _loadFailed;

  int get nextIdentity => _nextIdentity;

  /// Number of record visits performed by full-table scans.
  ///
  /// Diagnostic for callers that must not grow quadratically: a query or
  /// allocation that reads the derived lookups costs zero visits.
  @visibleForTesting
  int get debugTableScanVisitCountForTesting => _debugTableScanVisits;
  int _debugTableScanVisits = 0;

  /// Validates the derived lookup structures against the record table.
  ///
  /// Throws a [StateError] when the per-file index, the device-id counts or
  /// the cached maximum identity disagree with a full recomputation.
  @visibleForTesting
  void debugValidateDerivedState() {
    final cachedMax = _maxIdentityValue();
    final expectedByFileId = <int, Map<String, ExportProvenanceRecord>>{};
    final expectedDeviceCounts = <String, int>{};
    var expectedMax = 0;
    var visited = 0;
    for (final record in _fullTableScan()) {
      visited++;
      if (!identical(_records[record.path], record)) {
        throw StateError('provenance record path is not its table key');
      }
      expectedByFileId
          .putIfAbsent(
            record.fileId,
            () => <String, ExportProvenanceRecord>{},
          )[record.path] = record;
      final deviceId = record.deviceId;
      if (deviceId != null) {
        expectedDeviceCounts[deviceId] =
            (expectedDeviceCounts[deviceId] ?? 0) + 1;
      }
      if (record.identity > expectedMax) expectedMax = record.identity;
    }
    if (visited != _records.length) {
      throw StateError('provenance table scan missed records');
    }
    if (cachedMax != expectedMax || _maxIdentity != expectedMax) {
      throw StateError(
        'derived maximum identity $_maxIdentity does not match the recorded '
        'maximum $expectedMax',
      );
    }
    if (_byFileId.length != expectedByFileId.length) {
      throw StateError('per-file index has unexpected file ids');
    }
    for (final entry in expectedByFileId.entries) {
      final actual = _byFileId[entry.key];
      if (actual == null || actual.length != entry.value.length) {
        throw StateError('per-file index mismatch for file ${entry.key}');
      }
      for (final item in entry.value.entries) {
        if (!identical(actual[item.key], item.value)) {
          throw StateError('per-file index mismatch at ${item.key}');
        }
      }
    }
    if (_deviceIdCounts.length != expectedDeviceCounts.length) {
      throw StateError('device index has unexpected device ids');
    }
    for (final entry in expectedDeviceCounts.entries) {
      if (_deviceIdCounts[entry.key] != entry.value) {
        throw StateError('device index count mismatch for ${entry.key}');
      }
    }
    for (final count in _deviceIdCounts.values) {
      if (count <= 0) {
        throw StateError('device index holds a non-positive count');
      }
    }
    if (_nextIdentity < 1 || _nextIdentity <= _maxIdentity) {
      throw StateError(
        'next identity $_nextIdentity must exceed the recorded maximum '
        '$_maxIdentity',
      );
    }
  }

  static String _norm(String path) => p.normalize(p.absolute(path));

  ExportProvenanceRecord? recordFor(String path) => _records[_norm(path)];

  /// O(1) lookup for callers that already hold a normalised path key.
  ExportProvenanceRecord? recordForKey(String normalizedKey) =>
      _records[normalizedKey];

  /// Visits every record in the table once, counting each visit for
  /// [debugTableScanVisitCountForTesting].
  Iterable<ExportProvenanceRecord> _fullTableScan() sync* {
    for (final record in _records.values) {
      _debugTableScanVisits++;
      yield record;
    }
  }

  List<ExportProvenanceRecord> recordsForFileId(int fileId) {
    final bucket = _byFileId[fileId];
    if (bucket == null) return const <ExportProvenanceRecord>[];
    return bucket.values.toList(growable: false);
  }

  Set<String> get knownDeviceIds => <String>{
        for (final entry in _deviceIdCounts.entries)
          if (entry.value > 0) entry.key,
      };

  /// Mints the next recording identity. Legacy `0` is never issued and an
  /// identity is never reused, even after a counter was damaged.
  int allocateIdentity() {
    final next = _mintIdentity();
    _revision++;
    _scheduleWrite();
    return next;
  }

  void _put(ExportProvenanceRecord record) {
    _addRecord(record.path, record);
    _revision++;
    _scheduleWrite();
  }

  /// Stores [record] at [key] and keeps the derived lookups in step.
  ///
  /// Does not touch [_revision] or schedule a write; public mutators own that.
  void _addRecord(String key, ExportProvenanceRecord record) {
    final previous = _records[key];
    if (previous != null) {
      final previousBucket = _byFileId[previous.fileId];
      if (previousBucket != null) {
        previousBucket.remove(key);
        if (previousBucket.isEmpty) _byFileId.remove(previous.fileId);
      }
      final previousDevice = previous.deviceId;
      if (previousDevice != null) {
        final count = _deviceIdCounts[previousDevice] ?? 0;
        if (count <= 1) {
          _deviceIdCounts.remove(previousDevice);
        } else {
          _deviceIdCounts[previousDevice] = count - 1;
        }
      }
    }
    _records[key] = record;
    _byFileId
        .putIfAbsent(
          record.fileId,
          () => <String, ExportProvenanceRecord>{},
        )[key] = record;
    final deviceId = record.deviceId;
    if (deviceId != null) {
      _deviceIdCounts[deviceId] = (_deviceIdCounts[deviceId] ?? 0) + 1;
    }
    if (!_maxIdentityDirty) {
      if (record.identity > _maxIdentity) {
        _maxIdentity = record.identity;
      } else if (previous != null &&
          previous.identity == _maxIdentity &&
          record.identity < _maxIdentity) {
        _maxIdentityDirty = true;
      }
    }
    if (record.identity + 1 > _nextIdentity) {
      _nextIdentity = record.identity + 1;
    }
  }

  /// Removes the record at [key] and updates the derived lookups.
  ///
  /// Does not touch [_revision] or schedule a write. A removed record that
  /// held the cached maximum marks it dirty for one lazy recomputation.
  ExportProvenanceRecord? _removeRecord(String key) {
    final removed = _records.remove(key);
    if (removed == null) return null;
    final bucket = _byFileId[removed.fileId];
    if (bucket != null) {
      bucket.remove(key);
      if (bucket.isEmpty) _byFileId.remove(removed.fileId);
    }
    final deviceId = removed.deviceId;
    if (deviceId != null) {
      final count = _deviceIdCounts[deviceId] ?? 0;
      if (count <= 1) {
        _deviceIdCounts.remove(deviceId);
      } else {
        _deviceIdCounts[deviceId] = count - 1;
      }
    }
    if (removed.identity == _maxIdentity) _maxIdentityDirty = true;
    return removed;
  }

  /// Rebuilds every derived lookup from [_records] with one table pass.
  void _rebuildDerived() {
    _byFileId.clear();
    _deviceIdCounts.clear();
    _maxIdentity = 0;
    _maxIdentityDirty = false;
    for (final record in _fullTableScan()) {
      _byFileId
          .putIfAbsent(
            record.fileId,
            () => <String, ExportProvenanceRecord>{},
          )[record.path] = record;
      final deviceId = record.deviceId;
      if (deviceId != null) {
        _deviceIdCounts[deviceId] = (_deviceIdCounts[deviceId] ?? 0) + 1;
      }
      if (record.identity > _maxIdentity) _maxIdentity = record.identity;
    }
  }

  /// Clears the table and the derived lookups.
  ///
  /// The identity counter and the lazy-maximum flag are left untouched, and
  /// nothing is marked for writing.
  void _clearAllRecords() {
    _records.clear();
    _byFileId.clear();
    _deviceIdCounts.clear();
    _maxIdentity = 0;
  }

  /// Returns the largest recorded identity, recomputing it once if dirty.
  int _maxIdentityValue() {
    if (_maxIdentityDirty) {
      var max = 0;
      for (final record in _fullTableScan()) {
        if (record.identity > max) max = record.identity;
      }
      _maxIdentity = max;
      _maxIdentityDirty = false;
    }
    return _maxIdentity;
  }

  /// Allocates the next identity without touching [_revision] or writing.
  int _mintIdentity() {
    final maxRecorded = _maxIdentityValue();
    var next = _nextIdentity;
    if (maxRecorded + 1 > next) next = maxRecorded + 1;
    if (next < 1) next = 1;
    _nextIdentity = next + 1;
    return next;
  }

  /// Records an unrecorded file as a legacy (`identity 0`) export of the
  /// device.
  ExportProvenanceRecord adoptLegacy({
    required String path,
    required int fileId,
    required ExportFileRole role,
    required String deviceId,
    required int bytes,
    required int modifiedUs,
    required int changedUs,
    required String sampleDigest,
  }) {
    _validateShape(
      bytes: bytes,
      sourceVersion: 1,
      sourceBytes: bytes,
      identity: legacyIdentity,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
    );
    if (fileId < 0) {
      throw ArgumentError.value(fileId, 'fileId', 'must not be negative');
    }
    final record = ExportProvenanceRecord(
      path: _norm(path),
      fileId: fileId,
      role: role,
      identity: legacyIdentity,
      sourceVersion: 1,
      sourceBytes: bytes,
      deviceId: deviceId,
      origin: ExportOrigin.legacy,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
      liveToken: null,
    );
    _put(record);
    return record;
  }

  /// Records a verified publish (or derived file) at [path].
  ExportProvenanceRecord recordVerified({
    required String path,
    required ExportFileRole role,
    required ExportOrigin origin,
    required int identity,
    required int sourceVersion,
    required int sourceBytes,
    required String? deviceId,
    required int bytes,
    required int modifiedUs,
    required int changedUs,
    required String sampleDigest,
    int? liveToken,
  }) {
    _validateShape(
      bytes: bytes,
      sourceVersion: sourceVersion,
      sourceBytes: sourceBytes,
      identity: identity,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
    );
    final normalized = _norm(path);
    final fileId = ExportCatalog.fileIdFromPath(normalized);
    if (fileId == null) {
      throw ArgumentError.value(path, 'path', 'must start with a file id');
    }
    final record = ExportProvenanceRecord(
      path: normalized,
      fileId: fileId,
      role: role,
      identity: identity,
      sourceVersion: sourceVersion,
      sourceBytes: sourceBytes,
      deviceId: deviceId,
      origin: origin,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
      liveToken: liveToken,
    );
    _put(record);
    return record;
  }

  /// Records a WAV derivative tied to its `.opus` source version.
  ExportProvenanceRecord recordDerivative({
    required String path,
    required ExportOrigin origin,
    required int identity,
    required int sourceVersion,
    required int sourceBytes,
    required String? deviceId,
    required int bytes,
    required int modifiedUs,
    required int changedUs,
    required String sampleDigest,
  }) {
    return recordVerified(
      path: path,
      role: ExportFileRole.wav,
      origin: origin,
      identity: identity,
      sourceVersion: sourceVersion,
      sourceBytes: sourceBytes,
      deviceId: deviceId,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
    );
  }

  /// Records a live `.opus` as a new identity at [sourceVersion].
  ExportProvenanceRecord recordLiveOpen({
    required String path,
    required int fileId,
    required String? deviceId,
    required int? liveToken,
    required int bytes,
    required int sourceVersion,
    required int sourceBytes,
    required int modifiedUs,
    required int changedUs,
    required String sampleDigest,
  }) {
    _validateShape(
      bytes: bytes,
      sourceVersion: sourceVersion,
      sourceBytes: sourceBytes,
      identity: legacyIdentity,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
    );
    if (fileId < 0) {
      throw ArgumentError.value(fileId, 'fileId', 'must not be negative');
    }
    final identity = _mintIdentity();
    final record = ExportProvenanceRecord(
      path: _norm(path),
      fileId: fileId,
      role: ExportFileRole.opus,
      identity: identity,
      sourceVersion: sourceVersion,
      sourceBytes: sourceBytes,
      deviceId: deviceId,
      origin: ExportOrigin.live,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
      liveToken: liveToken,
    );
    _put(record);
    return record;
  }

  /// Refreshes the file facts of a live record without touching its identity
  /// or version. Returns `null` (and mutates nothing) when [path] has no
  /// record.
  ExportProvenanceRecord? checkpointLive({
    required String path,
    required int bytes,
    required int sourceBytes,
    required int modifiedUs,
    required int changedUs,
    required String sampleDigest,
  }) {
    _validateShape(
      bytes: bytes,
      sourceVersion: 1,
      sourceBytes: sourceBytes,
      identity: legacyIdentity,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
    );
    final existing = recordFor(path);
    if (existing == null) return null;
    final updated = existing._copyWith(
      sourceBytes: sourceBytes,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
    );
    _put(updated);
    return updated;
  }

  /// Advances the `.opus` source version of the record at [path].
  ///
  /// Facts are only stored when all three are passed (the caller captured the
  /// file at exactly [sourceBytes]); otherwise the record becomes
  /// uncheckpointed (`modifiedUs = changedUs = 0`, empty digest) so a growing
  /// live file is not mistaken for a revised one. Returns `null` and mutates
  /// nothing when [path] has no record.
  ExportProvenanceRecord? advanceSourceVersion({
    required String path,
    required int sourceBytes,
    int? modifiedUs,
    int? changedUs,
    String? sampleDigest,
  }) {
    final int nextModified;
    final int nextChanged;
    final String nextDigest;
    if (modifiedUs != null && changedUs != null && sampleDigest != null) {
      nextModified = modifiedUs;
      nextChanged = changedUs;
      nextDigest = sampleDigest;
    } else {
      nextModified = 0;
      nextChanged = 0;
      nextDigest = '';
    }
    _validateShape(
      bytes: sourceBytes,
      sourceVersion: 1,
      sourceBytes: sourceBytes,
      identity: legacyIdentity,
      modifiedUs: nextModified,
      changedUs: nextChanged,
      sampleDigest: nextDigest,
    );
    if (sampleDigest != null &&
        sampleDigest.isNotEmpty &&
        !_hex32.hasMatch(sampleDigest)) {
      throw ArgumentError.value(
        sampleDigest,
        'sampleDigest',
        'must be 32 lowercase hex digits',
      );
    }
    final existing = recordFor(path);
    if (existing == null) return null;
    final updated = existing._copyWith(
      sourceVersion: existing.sourceVersion + 1,
      sourceBytes: sourceBytes,
      bytes: sourceBytes,
      modifiedUs: nextModified,
      changedUs: nextChanged,
      sampleDigest: nextDigest,
    );
    _put(updated);
    return updated;
  }

  /// Hands the record at [path] to a resumed live take.
  ///
  /// Identity, version, byte counts and file facts are kept so a take resumed
  /// after a restart keeps advancing the same versioned recording. Returns
  /// `null` and mutates nothing when [path] has no record.
  ExportProvenanceRecord? adoptResumedTake({
    required String path,
    required int? liveToken,
    required String? deviceId,
  }) {
    final existing = recordFor(path);
    if (existing == null) return null;
    final updated = existing._copyWith(
      origin: ExportOrigin.live,
      liveToken: liveToken,
      deviceId: deviceId,
    );
    _put(updated);
    return updated;
  }

  /// Moves the record at [from] to the normalized destination [to].
  void renamePath(String from, String to) {
    final sourceKey = _norm(from);
    final targetKey = _norm(to);
    final existing = _removeRecord(sourceKey);
    if (existing == null) return;
    _addRecord(targetKey, existing._copyWith(path: targetKey));
    _revision++;
    _scheduleWrite();
  }

  void forget(String path) {
    final removed = _removeRecord(_norm(path));
    if (removed == null) return;
    _revision++;
    _scheduleWrite();
  }

  /// Forgets records of [fileId] whose path no longer exists on disk.
  int forgetMissingForFileId(int fileId) {
    final keys = List<String>.of(
      _byFileId[fileId]?.keys ?? const <String>[],
    );
    var removed = 0;
    for (final key in keys) {
      if (FileSystemEntity.typeSync(key, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      if (_removeRecord(key) != null) removed++;
    }
    if (removed > 0) {
      _revision++;
      _scheduleWrite();
    }
    return removed;
  }

  /// Forgets records whose normalized path is not in [existingPaths].
  int pruneMissing(Set<String> existingPaths) {
    final keep = existingPaths.map(_norm).toSet();
    var removed = 0;
    for (final key in _records.keys.toList()) {
      if (keep.contains(key)) continue;
      if (_removeRecord(key) != null) removed++;
    }
    if (removed > 0) {
      _revision++;
      _scheduleWrite();
    }
    return removed;
  }

  /// Moves every record whose deviceId == [from] to [to]; returns the count
  /// changed.
  int migrateDeviceOwner({required String from, required String to}) {
    if (from.isEmpty) {
      throw ArgumentError.value(from, 'from', 'must not be empty');
    }
    if (to.isEmpty) {
      throw ArgumentError.value(to, 'to', 'must not be empty');
    }
    if (from == to) return 0;
    if (_loadFailed || (enabled && !_loaded)) return 0;
    if ((_deviceIdCounts[from] ?? 0) == 0) return 0;
    final keys = <String>[
      for (final entry in _records.entries)
        if (entry.value.deviceId == from) entry.key,
    ];
    var moved = 0;
    for (final key in keys) {
      final record = _records[key];
      if (record == null || record.deviceId != from) continue;
      _addRecord(key, record._copyWith(deviceId: to));
      moved++;
    }
    if (moved > 0) {
      _revision++;
      _scheduleWrite();
    }
    return moved;
  }

  /// Loads the index. A disabled index never reads or writes and is loaded
  /// from construction.
  Future<void> load() async {
    if (!enabled) {
      _loaded = true;
      return;
    }
    if (_loaded) return;
    try {
      await _loadFromDisk();
    } catch (error) {
      _loadFailed = true;
      _loaded = true;
      _clearAllRecords();
      logAppError(
        'export provenance index load failed',
        'stage=load class=${error.runtimeType}',
      );
    }
  }

  Future<void> _loadFromDisk() async {
    File file;
    try {
      file = await _path();
    } catch (error) {
      _loadFailed = true;
      _loaded = true;
      _clearAllRecords();
      logAppError(
        'export provenance index load failed',
        'stage=resolve class=${error.runtimeType}',
      );
      return;
    }
    final main = await _scanCandidate(file);
    final backup = await _scanCandidate(File('${file.path}.bak'));
    if (main.document != null || backup.document != null) {
      final fromBackup = main.document == null;
      _loadedFromBackup = fromBackup;
      _applyDocument((main.document ?? backup.document)!);
      _loadFailed = false;
      _loaded = true;
      if (_revision > _writtenRevision) _scheduleWrite();
      return;
    }
    _loaded = true;
    if (!main.exists && !backup.exists) {
      // Normal first run: nothing to read and nothing to write here.
      _loadFailed = false;
      return;
    }
    _loadFailed = true;
    _clearAllRecords();
    // Self-heal: move readable, definitely invalid candidates aside so the
    // next launch starts clean. Foreign-version and unreadable candidates are
    // left exactly where they are.
    if (main.definitelyInvalid) _moveAside(main.file);
    if (backup.definitelyInvalid) _moveAside(backup.file);
    logAppError(
      'export provenance index load failed',
      'stage=load class=invalidDocument',
    );
  }

  Future<_CandidateScan> _scanCandidate(File candidate) async {
    final scan = _CandidateScan(candidate);
    try {
      scan.exists = FileSystemEntity.typeSync(
            candidate.path,
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound;
    } catch (_) {
      scan.exists = false;
    }
    if (!scan.exists) return scan;
    List<int> bytes;
    try {
      bytes = await candidate.readAsBytes();
    } catch (_) {
      // Unreadable (permissions, a directory, an I/O error): it may become
      // readable later, so it is never moved aside.
      return scan;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      scan.definitelyInvalid = true;
      return scan;
    }
    if (decoded is! Map) {
      scan.definitelyInvalid = true;
      return scan;
    }
    final map = decoded.cast<String, Object?>();
    final version = map['version'];
    if (version is int && version != schemaVersion) {
      // Another build owns this file; keep it readable for that build.
      return scan;
    }
    final document = _validateDocument(map);
    if (document == null) {
      scan.definitelyInvalid = true;
    } else {
      scan.document = document;
    }
    return scan;
  }

  static _LoadedDocument? _validateDocument(Map<String, Object?> doc) {
    final version = doc['version'];
    if (version is! int || version != schemaVersion) return null;
    final nextIdentity = doc['nextIdentity'];
    if (nextIdentity is! int || nextIdentity < 0) return null;
    final updatedAt = doc['updatedAt'];
    if (updatedAt != null && updatedAt is! String) return null;
    final rawRecords = doc['records'];
    if (rawRecords is! List) return null;
    final records = <String, ExportProvenanceRecord>{};
    for (final raw in rawRecords) {
      final record = ExportProvenanceRecord._fromJson(raw);
      if (record == null) return null;
      final key = _norm(record.path);
      if (records.containsKey(key)) return null;
      records[key] = record._copyWith(path: key);
    }
    return _LoadedDocument(records, nextIdentity);
  }

  void _applyDocument(_LoadedDocument document) {
    final preLoad = Map<String, ExportProvenanceRecord>.of(_records);
    _clearAllRecords();
    _records.addAll(document.records);
    for (final entry in preLoad.entries) {
      _records.putIfAbsent(entry.key, () => entry.value);
    }
    _rebuildDerived();
    var next = document.nextIdentity;
    if (next < _maxIdentity + 1) next = _maxIdentity + 1;
    if (next < 1) next = 1;
    if (_nextIdentity > next) next = _nextIdentity;
    _nextIdentity = next;
  }

  void _moveAside(File source) {
    try {
      var destination = '${source.path}.corrupt';
      var suffix = 1;
      while (FileSystemEntity.typeSync(destination, followLinks: false) !=
          FileSystemEntityType.notFound) {
        destination = '${source.path}.corrupt.$suffix';
        suffix++;
      }
      source.renameSync(destination);
      debugPrint('[ExportProvenance] moved an invalid index file aside');
    } catch (error) {
      logAppError(
        'export provenance index self-heal failed',
        'stage=selfHeal class=${error.runtimeType}',
      );
    }
  }

  /// Waits until every change recorded so far is on disk (or failed).
  Future<void> flush() async {
    if (!enabled) return;
    while (true) {
      final scheduled = _writing || _dirty;
      await _writeChain;
      if (!scheduled && !_writing && !_dirty) return;
      if (_writtenRevision >= _revision) return;
    }
  }

  /// Flushes and detaches this index from the process-wide drain set.
  Future<void> close() async {
    await flush();
    _active.remove(this);
  }

  /// Test hook: drains every registered enabled index.
  @visibleForTesting
  static Future<void> debugDrainPendingWrites() async {
    for (final index in _active.toList()) {
      try {
        await index.flush().timeout(const Duration(seconds: 2));
      } catch (_) {
        // A late or failed write must never fail a test teardown.
      }
    }
  }

  Future<File> _path() async {
    final injected = debugFile ?? debugFileOverride;
    if (injected != null) return injected;
    return debugFile = await AppPaths.supportFile('export_provenance.json');
  }

  void _scheduleWrite() {
    if (!enabled || !_loaded || _loadFailed) return;
    if (_writing) {
      _dirty = true;
      return;
    }
    _writing = true;
    _writeChain = _writeChain.then((_) async {
      do {
        _dirty = false;
        final revision = _revision;
        await _writeOnce(revision);
        if (_revision != revision) _dirty = true;
      } while (_dirty);
      _writing = false;
    }).catchError((Object error, StackTrace stack) {
      _writing = false;
      logAppError(
        'export provenance index write chain failed',
        'stage=write class=${error.runtimeType}',
      );
    });
  }

  Future<void> _writeOnce(int revision) async {
    File? file;
    File? temp;
    try {
      file = await _path();
      await file.parent.create(recursive: true);
      temp = File('${file.path}.tmp');
      final sorted = _records.values.toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      final document = <String, Object?>{
        'version': schemaVersion,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
        'nextIdentity': _nextIdentity,
        'records': <Object?>[for (final record in sorted) record.toJson()],
      };
      await temp.writeAsString(jsonEncode(document), flush: true);
      if (!_loadedFromBackup && await file.exists()) {
        try {
          await file.copy('${file.path}.bak');
        } catch (_) {
          // The backup is a recovery aid; losing it must not block a write.
        }
      }
      await temp.rename(file.path);
      if (_loadedFromBackup) {
        // The generation we recovered from may be damaged: the committed main
        // becomes the backup instead of copying the damaged file over it.
        try {
          await file.copy('${file.path}.bak');
          _loadedFromBackup = false;
        } catch (_) {
          // Retried by the next write; a committed index is never blocked.
        }
      }
      _writtenRevision = revision;
    } catch (error) {
      final leftover = temp;
      if (leftover != null) {
        try {
          if (await leftover.exists()) await leftover.delete();
        } catch (_) {
          // Best effort: a leftover temp must not mask the write error.
        }
      }
      logAppError(
        'export provenance index write failed',
        'stage=write class=${error.runtimeType}',
      );
    }
  }
}

class _CandidateScan {
  _CandidateScan(this.file);

  final File file;
  bool exists = false;
  bool definitelyInvalid = false;
  _LoadedDocument? document;
}

class _LoadedDocument {
  const _LoadedDocument(this.records, this.nextIdentity);

  final Map<String, ExportProvenanceRecord> records;
  final int nextIdentity;
}
