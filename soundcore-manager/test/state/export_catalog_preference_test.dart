// Export catalogue preference for several local versions of one recording id.
//
// A file name alone does not prove which recording a local export belongs to.
// A newly verified download must become the row of its id even when a renamed
// sibling such as `<id>_old.opus` was the preferred row before, both in memory
// and after a restart; a derived WAV whose recorded source version no longer
// matches its Opus loses the preferred slot at once and after a reload, while
// legacy WAV/Opus pairs without any record keep the historical WAV
// preference. Everything here runs against an isolated temporary root with
// synthetic bytes: no device, socket or fixed port is involved.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;
late _FakeWifi _wifi;
late _IdleBle _ble;
int _idSeq = 0;

const String _deviceId = 'DEV-PREF-A';

int _nextId() => 1791000000 + (++_idSeq) * 100;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('export_catalog_preference_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await _drainTranscriptWrites();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _wifi = _FakeWifi();
    _ble = _IdleBle();
    await AppSettingsStore.debugDrainPendingWrites();
    try {
      if (await _root.settingsFile.exists()) await _root.settingsFile.delete();
    } catch (_) {}
    _deleteIfExists(_root.exportsDir);
    for (final path in <String>[
      _root.transcriptsFile.path,
      '${_root.transcriptsFile.path}.tmp',
    ]) {
      _deleteIfExists(File(path));
    }
    final provenance = await AppPaths.supportFile('export_provenance.json');
    for (final path in <String>[
      provenance.path,
      '${provenance.path}.bak',
      '${provenance.path}.tmp',
    ]) {
      _deleteIfExists(File(path));
    }
  });

  tearDown(() async {
    await _wifi.close();
    await _ble.dispose();
    _deleteIfExists(_root.exportsDir);
  });

  group('export catalogue preference', () {
    test(
      'newestPathsFirst keeps its default order and honours an optional rank '
      'override',
      () {
        const id1 = '1791007700';
        const id2 = '1791007701';
        const id3 = '1791007702';
        final paths = <String>[
          '/x/$id1.opus',
          '/x/$id1.wav',
          '/x/${id1}_old.opus',
          '/x/$id1.opus.bin',
          '/x/$id2.opus',
          '/x/$id2.opus.bin',
          '/x/$id3.wav',
          '/x/$id3.opus',
        ];

        final defaultOrder = ExportCatalog.newestPathsFirst(paths);
        expect(
          defaultOrder,
          <String>['/x/$id3.wav', '/x/$id2.opus', '/x/$id1.wav'],
          reason:
              'without a rank the historical preference order is unchanged: '
              'ids newest-first, WAV first, non-raw over raw, wider name last',
        );

        // The rank override is invoked without spelling the named argument so
        // the controller tests in this file still compile on a tree that
        // predates it; the assertion below fails when the parameter is absent.
        List<String>? ranked;
        Object? failure;
        try {
          ranked = Function.apply(
            ExportCatalog.newestPathsFirst,
            <Object?>[paths],
            <Symbol, Object?>{
              #rank: (String path) {
                if (path.endsWith('_old.opus')) return 5;
                if (path == '/x/$id3.wav' || path == '/x/$id3.opus') {
                  return 2;
                }
                if (path.endsWith('.wav')) return 0;
                return 1;
              },
            },
          ) as List<String>;
        } catch (error) {
          failure = error;
        }
        expect(
          failure,
          isNull,
          reason: 'newestPathsFirst must accept the optional rank override',
        );
        expect(
          ranked,
          <String>['/x/$id3.wav', '/x/$id2.opus', '/x/${id1}_old.opus'],
          reason:
              'a higher rank wins, and equal ranks fall back to the default '
              'preference (WAV > non-raw > wider name)',
        );

        final tieOnly = Function.apply(
          ExportCatalog.newestPathsFirst,
          <Object?>[paths],
          <Symbol, Object?>{#rank: (String _) => 0},
        ) as List<String>;
        expect(
          tieOnly,
          defaultOrder,
          reason: 'equal ranks reproduce the default order exactly',
        );
      },
    );

    test('a newly verified download becomes the row of its id over a renamed '
        'sibling without an active device', () async {
      final id = _nextId();
      await _root.exportsDir.create(recursive: true);
      final oldPath = p.join(_root.exportsDir.path, '${id}_old.opus');
      await File(oldPath)
          .writeAsBytes(List<int>.filled(320, 0x11), flush: true);

      final c = await _controller(load: false);
      c.exportedPaths = <String>[oldPath];
      c.localPathsByFileId[id] = oldPath;

      final newPath = await _writeTarget(id, bytes: 160, fill: 0x22);
      await _wifiDownload(c, id, newPath);

      expect(c.wifiExportVerified, isTrue);
      expect(c.wifiExportSavedPaths, <String>[newPath]);
      expect(
        c.localPathsByFileId[id],
        newPath,
        reason:
            'the verified download must be the preferred row even when a '
            'renamed sibling was there before',
      );
      expect(c.exportedPaths.first, newPath);
      expect(
        c.exportedPaths,
        <String>[newPath],
        reason:
            'the id keeps one catalogue row and it is the newly verified '
            'download, not the renamed sibling',
      );
      expect(c.exportedPaths.contains(oldPath), isFalse);
      expect(c.localPathFor(id), newPath);
      expect(c.recordingView(RecordingReference(fileId: id)).path, newPath);
      expect(
        File(oldPath).readAsBytesSync(),
        List<int>.filled(320, 0x11),
        reason: 'the renamed sibling keeps its bytes',
      );
      _expectProjection(c);
    });

    test('a verified download outranks an unrecorded renamed sibling and stays '
        'preferred after a restart', () async {
      final id = _nextId();
      await _root.exportsDir.create(recursive: true);
      final oldPath = p.join(_root.exportsDir.path, '${id}_old.opus');
      await File(oldPath)
          .writeAsBytes(List<int>.filled(320, 0x11), flush: true);

      final c1 = await _controller(load: true);
      expect(
        c1.localPathsByFileId[id],
        oldPath,
        reason: 'the legacy file is the only row at first',
      );

      final newPath = await _writeTarget(id, bytes: 160, fill: 0x22);
      await _wifiDownload(c1, id, newPath);

      expect(
        c1.localPathsByFileId[id],
        newPath,
        reason: 'verified provenance outranks an unrecorded legacy sibling',
      );
      expect(c1.exportedPaths.first, newPath);
      expect(c1.exportedPaths, <String>[
        newPath,
      ], reason: 'the verified download owns the single row of its id');
      expect(c1.recordingView(RecordingReference(fileId: id)).path, newPath);
      _expectProjection(c1);

      await _waitForProvenance(<String>[newPath]);
      c1.dispose();
      final c2 = await _controller(load: true);
      expect(
        c2.localPathsByFileId[id],
        newPath,
        reason: 'the preferred row survives a restart',
      );
      expect(c2.exportedPaths.first, newPath);
      expect(c2.exportedPaths, <String>[newPath]);
      expect(c2.recordingView(RecordingReference(fileId: id)).path, newPath);
      _expectProjection(c2);
    });

    test('a newer verified copy outranks an earlier verified copy that was '
        'renamed, in memory and after a restart', () async {
      final id = _nextId();
      final c1 = await _controller(load: true, withDevice: true);
      final firstPath = await _writeTarget(id, bytes: 160, fill: 0x33);
      await _wifiDownload(c1, id, firstPath);
      expect(c1.localPathsByFileId[id], firstPath);

      final oldPath = await c1.renameLocalExport(firstPath, 'old');
      expect(oldPath, p.join(_root.exportsDir.path, '${id}_old.opus'));
      expect(c1.localPathsByFileId[id], oldPath);
      expect(c1.exportedPaths, <String>[
        oldPath,
      ], reason: 'the renamed copy is the only row before the next download');

      final secondPath = await _writeTarget(id, bytes: 160, fill: 0x44);
      expect(secondPath, firstPath);
      await _wifiDownload(c1, id, secondPath);

      expect(
        c1.localPathsByFileId[id],
        secondPath,
        reason:
            'the newer verified copy outranks the renamed earlier verified '
            'copy',
      );
      expect(c1.exportedPaths.first, secondPath);
      expect(c1.exportedPaths, <String>[
        secondPath,
      ], reason: 'the newer verified copy owns the single row of its id');
      expect(c1.recordingView(RecordingReference(fileId: id)).path, secondPath);
      _expectProjection(c1);

      await _waitForProvenance(<String>[oldPath, secondPath]);
      c1.dispose();
      final c2 = await _controller(load: true, withDevice: true);
      expect(
        c2.localPathsByFileId[id],
        secondPath,
        reason: 'the newer identity stays preferred after a restart',
      );
      expect(c2.exportedPaths.first, secondPath);
      expect(c2.exportedPaths, <String>[secondPath]);
      expect(c2.recordingView(RecordingReference(fileId: id)).path, secondPath);
      _expectProjection(c2);
    });

    test(
      'a stale WAV leaves the preferred row at once and after a reload while '
      'legacy ties keep the WAV preference',
      () async {
        final id = _nextId();
        final c1 = await _controller(
          load: true,
          withDevice: true,
          wavConverter: _writeWavBesideOpus,
        );
        final opusPath = await _writeTarget(id, bytes: 160, fill: 0x11);
        final wavPath = p.join(_root.exportsDir.path, '$id.wav');
        c1.autoGenerateWav = true;
        await _wifiDownload(c1, id, opusPath);
        expect(c1.wifiExportSavedPaths, <String>[wavPath]);
        expect(
          c1.localPathsByFileId[id],
          wavPath,
          reason: 'a current WAV is still preferred over its Opus',
        );
        expect(c1.exportedPaths, <String>[wavPath]);
        final firstWavBytes = File(wavPath).readAsBytesSync();
        expect(firstWavBytes.length, greaterThan(44));
        expect(File(opusPath).lengthSync(), 160);

        // A newer verified download arrives while WAV copies are switched
        // off: the WAV describes the previous identity and is stale.
        c1.autoGenerateWav = false;
        await _writeTarget(id, bytes: 320, fill: 0x22);
        await _wifiDownload(c1, id, opusPath, payloadBytes: 320);
        expect(c1.wifiExportSavedPaths, <String>[opusPath]);
        expect(
          c1.localPathsByFileId[id],
          opusPath,
          reason: 'a stale WAV must not own the row any more',
        );
        expect(c1.exportedPaths.first, opusPath);
        expect(c1.exportedPaths, <String>[
          opusPath,
        ], reason: 'the stale WAV no longer owns the row of its id');
        expect(c1.recordingView(RecordingReference(fileId: id)).path, opusPath);
        expect(
          File(wavPath).existsSync(),
          isTrue,
          reason: 'a demoted WAV is not deleted or moved',
        );
        expect(File(wavPath).readAsBytesSync(), firstWavBytes);
        _expectProjection(c1);

        await _waitForProvenance(<String>[
          wavPath,
          opusPath,
          '"sourceBytes":320',
        ]);
        c1.dispose();
        final c2 = await _controller(
          load: true,
          withDevice: true,
          wavConverter: _writeWavBesideOpus,
        );
        expect(
          c2.localPathsByFileId[id],
          opusPath,
          reason: 'a stale WAV stays demoted after a restart',
        );
        expect(c2.exportedPaths.first, opusPath);
        expect(c2.exportedPaths, <String>[opusPath]);
        expect(c2.recordingView(RecordingReference(fileId: id)).path, opusPath);
        _expectProjection(c2);

        // A stale recorded WAV against an unrecorded legacy renamed Opus is
        // a rank tie, and the historical WAV preference still wins it.
        final legacyOldPath = p.join(_root.exportsDir.path, '${id}_old.opus');
        File(opusPath).deleteSync();
        File(legacyOldPath)
            .writeAsBytesSync(List<int>.filled(160, 0x55), flush: true);
        await c2.refreshLocalFiles();
        expect(
          c2.localPathsByFileId[id],
          wavPath,
          reason:
              'a stale WAV and an unrecorded legacy sibling tie on rank, so '
              'the historical preference order decides',
        );
        expect(File(legacyOldPath).existsSync(), isTrue);
        expect(
          c2.exportedPaths,
          <String>[wavPath],
          reason:
              'a stale WAV and an unrecorded legacy sibling tie on rank, so '
              'the historical preference order decides the single row',
        );
        _expectProjection(c2);
      },
    );

    test('preference is per id: legacy pairs keep their WAV while a verified '
        'download beats a renamed legacy sibling', () async {
      final id1 = _nextId();
      final id2 = id1 + 1;
      final id3 = id1 + 2;
      await _root.exportsDir.create(recursive: true);
      final opus1 = p.join(_root.exportsDir.path, '$id1.opus');
      final wav1 = p.join(_root.exportsDir.path, '$id1.wav');
      File(opus1).writeAsBytesSync(List<int>.filled(320, 0x11), flush: true);
      File(wav1).writeAsBytesSync(_wavForOpus(320), flush: true);
      final old2 = p.join(_root.exportsDir.path, '${id2}_old.opus');
      File(old2).writeAsBytesSync(List<int>.filled(320, 0x33), flush: true);
      final opus3 = p.join(_root.exportsDir.path, '$id3.opus');
      final raw3 = p.join(_root.exportsDir.path, '$id3.opus.bin');
      File(opus3).writeAsBytesSync(List<int>.filled(160, 0x44), flush: true);
      File(raw3).writeAsBytesSync(List<int>.filled(160, 0x55), flush: true);

      expect(
        ExportCatalog.newestPathsFirst(<String>[
          opus1,
          wav1,
          old2,
          raw3,
          opus3,
        ]),
        <String>[opus3, old2, wav1],
        reason:
            'the default helper keeps ids newest-first, WAV first and '
            'non-raw over raw',
      );

      final c = await _controller(load: false);
      await c.refreshLocalFiles();
      expect(
        c.localPathsByFileId[id1],
        wav1,
        reason: 'a legacy WAV/Opus pair keeps the WAV preference',
      );
      expect(
        c.exportedPaths,
        <String>[opus3, old2, wav1],
        reason:
            'the catalogue keeps one row per id: newest id first, the WAV '
            'for a legacy pair, the non-raw file over the raw fallback',
      );
      expect(c.localPathsByFileId[id2], old2);
      expect(
        c.localPathsByFileId[id3],
        opus3,
        reason: 'a non-raw Opus outranks its raw encrypted fallback',
      );
      _expectProjection(c);

      final new2 = await _writeTarget(id2, bytes: 160, fill: 0x66);
      await _wifiDownload(c, id2, new2);
      expect(
        c.localPathsByFileId[id2],
        new2,
        reason: 'a verified download beats a renamed legacy sibling',
      );
      expect(c.exportedPaths, <String>[opus3, new2, wav1]);
      expect(c.exportedPaths.contains(old2), isFalse);
      expect(c.recordingView(RecordingReference(fileId: id2)).path, new2);
      expect(c.localPathsByFileId[id1], wav1);
      expect(c.localPathsByFileId[id3], opus3);
      _expectProjection(c);
    });
  });
}

Future<RecorderController> _controller({
  required bool load,
  bool withDevice = false,
  Future<String> Function(String path)? wavConverter,
}) async {
  final c = RecorderController(
    loadPersistedState: load,
    ble: _ble,
    wifi: _wifi,
    wavConverter: wavConverter,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: load
        ? () async => (bound: false, device: null, info: null)
        : null,
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c
    ..connected = true
    ..encryptReady = true
    ..bound = true
    ..phase = AppPhase.ready
    ..autoRealtime = false;
  if (withDevice) {
    c.activeDevice = ScannedDevice(
      id: _deviceId,
      name: 'Recorder A',
      rssi: -50,
    );
  }
  addTearDown(c.dispose);
  if (load) {
    await c.transcriptsReady;
    await _until(() => c.settingsReady, reason: 'settings loaded');
    await _until(() => c.localLibraryLoaded, reason: 'local exports loaded');
    c.autoRealtime = false;
  }
  return c;
}

Future<String> _writeTarget(int id, {int bytes = 160, int fill = 0x11}) async {
  await _root.exportsDir.create(recursive: true);
  final file = File('${_root.exportsDir.path}/$id.opus');
  await file.writeAsBytes(List<int>.filled(bytes, fill), flush: true);
  return file.path;
}

Future<void> _wifiDownload(
  RecorderController c,
  int id,
  String path, {
  int payloadBytes = 160,
}) async {
  _wifi.nextPlan = WifiExportPlan(
    targetDir: _root.exportsDir.path,
    items: <WifiExportPlanItem>[
      WifiExportPlanItem(fileId: id, payloadBytes: payloadBytes),
    ],
  );
  _wifi.rawPaths = <String>[path];
  await c.continuePendingWifiExport();
}

/// Models the automatic `.opus -> .wav` converter: writes `<id>.wav.part`
/// and renames it over `<id>.wav`.
Future<String> _writeWavBesideOpus(String opusPath) async {
  final bytes = File(opusPath).readAsBytesSync();
  final stem = opusPath.substring(0, opusPath.length - '.opus'.length);
  final wavPath = '$stem.wav';
  final partial = File('$wavPath.part');
  partial.writeAsBytesSync(_wavForOpus(bytes.length), flush: true);
  final wav = File(wavPath);
  if (wav.existsSync()) wav.deleteSync();
  partial.renameSync(wavPath);
  return wavPath;
}

const int _opusFrameBytes = 160;
const int _pcmBytesPerOpusFrame = 1920;

/// A synthetic 48 kHz mono 16-bit WAV whose duration matches [opusBytes] of
/// raw Opus frames (20 ms per 160 B frame).
Uint8List _wavForOpus(int opusBytes) {
  if (opusBytes <= 0 || opusBytes % _opusFrameBytes != 0) {
    throw ArgumentError.value(opusBytes, 'opusBytes');
  }
  final pcmBytes = (opusBytes ~/ _opusFrameBytes) * _pcmBytesPerOpusFrame;
  final data = ByteData(44 + pcmBytes);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 48000, Endian.little);
  data.setUint32(28, 96000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, pcmBytes, Endian.little);
  return data.buffer.asUint8List();
}

void _expectProjection(RecorderController c) {
  final expected = <int, String>{};
  for (final path in c.exportedPaths) {
    final id = ExportCatalog.fileIdFromPath(path);
    if (id != null) expected[id] = path;
  }
  expect(
    c.localPathsByFileId,
    expected,
    reason:
        'localPathsByFileId must be the exact {fileId: path} projection of '
        'the sorted exportedPaths',
  );
}

Future<File> _provenanceFile() =>
    AppPaths.supportFile('export_provenance.json');

Future<void> _waitForProvenance(
  List<String> paths, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final file = await _provenanceFile();
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final text = file.existsSync() ? file.readAsStringSync() : '';
    if (paths.every(text.contains)) return;
    if (DateTime.now().isAfter(deadline)) {
      fail('export provenance was not persisted for ${paths.join(', ')}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _drainTranscriptWrites() async {
  for (var i = 0; i < 10; i++) {
    try {
      await TranscriptStore.debugDrainPendingWrites();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void _deleteIfExists(FileSystemEntity entity) {
  try {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.directory) {
      Directory(entity.path).deleteSync(recursive: true);
    } else {
      File(entity.path).deleteSync();
    }
  } catch (_) {}
}

class _IdleBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<bool> get connectionState => _connection.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => true;
  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}

class _FakeWifi extends WifiExportService {
  _FakeWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final _progress = StreamController<ExportProgress>.broadcast();
  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  WifiExportPlan? nextPlan;
  List<String> rawPaths = const <String>[];
  bool emitAwaitJoin = false;
  bool waitResult = true;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async => nextPlan;

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    if (emitAwaitJoin) {
      _progress.add(ExportProgress(phase: ExportPhase.awaitJoin));
      await Future<void>.delayed(Duration.zero);
    }
    if (onConfigured != null) await onConfigured();
    return endpoint;
  }

  @override
  Future<List<String>> continuePendingBatch({
    BeforeTeardownHook? beforeTeardown,
  }) async {
    final paths = rawPaths;
    nextPlan = null;
    return paths;
  }

  @override
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = WifiExportService.softApProbeInterval,
    Duration timeout = WifiExportService.softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async => waitResult;

  @override
  Future<WifiRecoveryResult> recoverHotspotSession() async =>
      const WifiRecoveryResult(WifiRecoveryOutcome.none);
}
