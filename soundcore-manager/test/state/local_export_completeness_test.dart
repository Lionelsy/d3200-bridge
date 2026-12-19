// Exact local-copy completeness, shared by every device-facing surface.
//
// `hasLocalExportCopy` backs the "已下载" marker, the single-row download lock
// and the Wi-Fi target list; `hasCompleteLocalExportCopy` backs the batch
// download gate. Both must use the delete path's rule (`_matchesExactLocalCopy`)
// so a truncated `.opus`, an unparsable WAV stub or a raw `.opus.bin` never
// looks saved. The answer is recomputed from cached *disk facts*, so delete /
// rename / conversion / list-refresh events must flip it without a restart.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // One list unit = 20 ms = one 160 B payload frame.
  const listUnit = OfflineFileEntry.listUnitsPerFrame;
  const frameBytes = OfflineFileEntry.payloadBytesPerFrame;

  late Directory directory;
  late RecorderController controller;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'local-export-completeness',
    );
    controller = RecorderController(loadPersistedState: false);
    controller.files = [OfflineFileEntry(fileId: 101, sizeBytes: listUnit)];
  });

  tearDown(() async {
    controller.dispose();
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  String opusPath(int fileId, {int length = frameBytes, String? label}) {
    final name = label == null ? '$fileId.opus' : '${fileId}_$label.opus';
    return (File(
      p.join(directory.path, name),
    )..writeAsBytesSync(List<int>.filled(length, 0xAA))).path;
  }

  String wavPath(int fileId, {int frames = 1, String? label}) {
    final name = label == null ? '$fileId.wav' : '${fileId}_$label.wav';
    return (File(
      p.join(directory.path, name),
    )..writeAsBytesSync(wavForOpus(frames * frameBytes))).path;
  }

  /// A plausible RIFF/WAVE prefix that is too short to carry a duration.
  String wavStubPath(int fileId, {int length = 20, String? label}) {
    final name = label == null ? '$fileId.wav' : '${fileId}_$label.wav';
    final bytes = Uint8List(length);
    if (length >= 12) {
      bytes.setRange(0, 4, const [0x52, 0x49, 0x46, 0x46]); // RIFF
      bytes.setRange(8, 12, const [0x57, 0x41, 0x56, 0x45]); // WAVE
    }
    return (File(p.join(directory.path, name))..writeAsBytesSync(bytes)).path;
  }

  void select(int fileId) {
    controller.selecting = true;
    controller.selectedFileIds.add(fileId);
  }

  group('exact rule', () {
    test('a byte-exact .opus is saved for display, batch and Wi-Fi', () async {
      controller.localPathsByFileId[101] = opusPath(101, label: 'Meeting');

      expect(controller.hasLocalExportCopy(101), isTrue);
      expect(controller.hasLocalExportCopyFresh(101), isTrue);
      expect(await controller.hasCompleteLocalExportCopy(101), isTrue);
      expect(controller.unexportedFiles, isEmpty);
      select(101);
      expect(controller.selectedUnexportedFiles, isEmpty);
    });

    test('a 159 B truncated .opus is missing on every surface', () async {
      controller.localPathsByFileId[101] = opusPath(101, length: 159);

      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(controller.hasLocalExportCopyFresh(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);
      select(101);
      expect(controller.selectedUnexportedFiles.map((file) => file.fileId), [
        101,
      ]);
    });

    test('a 20-byte WAV stub is missing on every surface', () async {
      controller.localPathsByFileId[101] = wavStubPath(101, length: 20);

      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(controller.hasLocalExportCopyFresh(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);
    });

    test('a duration-exact WAV counts; a longer WAV does not', () async {
      controller.localPathsByFileId[101] = wavPath(101, frames: 1);
      expect(controller.hasLocalExportCopy(101), isTrue);
      expect(await controller.hasCompleteLocalExportCopy(101), isTrue);
      expect(controller.unexportedFiles, isEmpty);

      // 40 ms against a 20 ms manifest is a different recording length.
      controller.localPathsByFileId[101] = wavPath(101, frames: 2);
      // In-place rewrites keep the directory snapshot timestamps unchanged.
      controller.invalidateLocalFileFactsForTesting();
      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);
    });

    test('a length-equal .opus.bin is still never a copy', () async {
      final raw = File(p.join(directory.path, '101_Raw.opus.bin'))
        ..writeAsBytesSync(List<int>.filled(frameBytes, 0xAB));
      controller.localPathsByFileId[101] = raw.path;

      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(controller.hasLocalExportCopyFresh(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);
    });

    test('.part and unknown suffixes are never copies', () async {
      final part = File(p.join(directory.path, '101_Meeting.wav.part'))
        ..writeAsBytesSync(wavForOpus(frameBytes));
      controller.localPathsByFileId[101] = part.path;
      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);

      final unknown = File(p.join(directory.path, '101_Meeting.ogg'))
        ..writeAsBytesSync(List<int>.filled(frameBytes, 0xAB));
      controller.localPathsByFileId[101] = unknown.path;
      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
    });

    test('a zero-byte manifest can never prove a copy', () async {
      // `sizeBytes` is list units, not bytes: 3 units yields 0 payload bytes.
      controller.files = [OfflineFileEntry(fileId: 101, sizeBytes: 3)];
      controller.localPathsByFileId[101] = opusPath(101);

      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);
    });

    test('an exact <id>.opus survives a bad derived WAV', () async {
      controller.localPathsByFileId[101] = wavStubPath(
        101,
        label: '周会',
        length: 20,
      );
      File(p.join(directory.path, '101.opus'))
          .writeAsBytesSync(List<int>.filled(frameBytes, 0xAB));

      expect(controller.hasLocalExportCopy(101), isTrue);
      expect(await controller.hasCompleteLocalExportCopy(101), isTrue);
      expect(controller.unexportedFiles, isEmpty);
    });

    test(
      'missing path, missing file and unknown id are all incomplete',
      () async {
        // No registry entry: the canonical `<id>.opus` fallback does not exist.
        expect(controller.hasLocalExportCopy(101), isFalse);
        expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
        expect(controller.hasLocalExportCopy(999), isFalse);
        expect(await controller.hasCompleteLocalExportCopy(999), isFalse);

        controller.localPathsByFileId[101] = p.join(
          directory.path,
          'gone.opus',
        );
        expect(controller.hasLocalExportCopy(101), isFalse);
        expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
      },
    );

    test('a path naming another recording is never accepted', () async {
      final other = File(p.join(directory.path, '102_Meeting.opus'))
        ..writeAsBytesSync(List<int>.filled(frameBytes, 0xAB));
      controller.localPathsByFileId[101] = other.path;

      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);
    });
  });

  group('cache invalidation', () {
    test('deleting the file turns the label off without a manual refresh',
        () async {
      final path = opusPath(101, label: 'Meeting');
      controller.localPathsByFileId[101] = path;
      expect(controller.hasLocalExportCopy(101), isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 2));
      File(path).deleteSync();

      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(controller.hasLocalExportCopyFresh(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);
    });

    test('renaming the file turns the label off until the catalogue moves',
        () async {
      final path = opusPath(101, label: 'Meeting');
      controller.localPathsByFileId[101] = path;
      expect(controller.hasLocalExportCopy(101), isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 2));
      final renamed = File(path)
          .renameSync(p.join(directory.path, '101_renamed.opus'))
          .path;
      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);

      controller.localPathsByFileId[101] = renamed;
      expect(controller.hasLocalExportCopy(101), isTrue);
      expect(controller.unexportedFiles, isEmpty);
    });

    test(
      'a completed WAV conversion is seen through a same-length rewrite',
      () {
        final valid = wavForOpus(frameBytes);
        final path = p.join(directory.path, '101.wav');
        // Same byte length as the finished WAV, but no readable header yet.
        File(path)
          ..writeAsBytesSync(Uint8List(valid.length))
          ..setLastModifiedSync(DateTime(2026, 1, 1, 12));
        controller.localPathsByFileId[101] = path;
        expect(
          controller.hasLocalExportCopy(101),
          isFalse,
          reason: 'the unfinished conversion must not look saved',
        );

        // Only the mtime changes; a length-only cache would stay false.
        File(path)
          ..writeAsBytesSync(valid)
          ..setLastModifiedSync(DateTime(2026, 1, 1, 12, 0, 5));

        expect(controller.hasLocalExportCopy(101), isTrue);
        expect(controller.unexportedFiles, isEmpty);
      },
    );

    test('a device-list refresh re-judges the same file against the new '
        'manifest', () {
      final path = opusPath(101);
      controller.localPathsByFileId[101] = path;
      expect(controller.hasLocalExportCopy(101), isTrue);

      // The device now reports 40 ms (320 B); the local copy is still 160 B.
      controller.files = [
        OfflineFileEntry(fileId: 101, sizeBytes: 2 * listUnit),
      ];
      expect(controller.hasLocalExportCopy(101), isFalse);
      expect(controller.unexportedFiles.map((file) => file.fileId), [101]);

      // Extending the stream to the new length restores the label.
      File(path)
        ..writeAsBytesSync(List<int>.filled(2 * frameBytes, 0xAB))
        ..setLastModifiedSync(DateTime(2026, 1, 2));
      expect(controller.hasLocalExportCopy(101), isTrue);
    });

    test('the fresh read sees an in-place header repair that keeps length and '
        'mtime', () {
      final valid = wavForOpus(frameBytes);
      final path = p.join(directory.path, '101.wav');
      final modified = DateTime(2026, 1, 1, 12);
      File(path)
        ..writeAsBytesSync(Uint8List(valid.length))
        ..setLastModifiedSync(modified);
      controller.localPathsByFileId[101] = path;
      expect(
        controller.hasLocalExportCopy(101),
        isFalse,
        reason: 'warm the fact cache with the unreadable header',
      );

      // Same path, same length, same mtime: only the header content changes.
      File(path)
        ..writeAsBytesSync(valid)
        ..setLastModifiedSync(modified);

      // Confirmation paths are required to bypass cached disk facts; the
      // ordinary read may keep the cached header for its short TTL.
      expect(controller.hasLocalExportCopyFresh(101), isTrue);
    });
  });

  group('Wi-Fi target list', () {
    ({RecorderController controller, _TestWifiExport wifi}) wifiHarness() {
      final wifi = _TestWifiExport();
      final c = RecorderController(
        loadPersistedState: false,
        ble: _TestBle(),
        wifi: wifi,
      )..encryptReady = true;
      addTearDown(c.dispose);
      return (controller: c, wifi: wifi);
    }

    test('an exact copy leaves no target and refuses to start', () async {
      final harness = wifiHarness();
      final c = harness.controller
        ..files = [OfflineFileEntry(fileId: 101, sizeBytes: listUnit)]
        ..localPathsByFileId[101] = opusPath(101);

      expect(await c.beginWifiExport(), isNull);
      expect(c.errorMessage, '所有录音均已导出');
      expect(harness.wifi.openCalls, 0);
    });

    test('a truncated copy is still a Wi-Fi target', () async {
      final harness = wifiHarness();
      final c = harness.controller
        ..files = [OfflineFileEntry(fileId: 101, sizeBytes: listUnit)]
        ..localPathsByFileId[101] = opusPath(101, length: 159);

      expect(await c.beginWifiExport(), isNotNull);
      expect(harness.wifi.openCalls, 1);
    });

    test('the selected Wi-Fi target uses the same exact rule', () async {
      final harness = wifiHarness();
      final c = harness.controller
        ..files = [
          OfflineFileEntry(fileId: 101, sizeBytes: listUnit),
          OfflineFileEntry(fileId: 102, sizeBytes: listUnit),
        ]
        ..localPathsByFileId[101] = opusPath(101)
        ..localPathsByFileId[102] = opusPath(102, length: 159);
      c.selectedFileIds.add(101);

      expect(await c.beginWifiExport(), isNull);
      expect(c.errorMessage, '所选录音均已导出');
      expect(harness.wifi.openCalls, 0);

      c.selectedFileIds.add(102);
      expect(await c.beginWifiExport(), isNotNull);
      expect(harness.wifi.openCalls, 1);
    });
  });
}

/// Minimal BLE stand-in: the controller only needs `isConnected` and empty
/// streams for the Wi-Fi start gate.
class _TestBle extends FakeBleServiceBase {
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

/// Records whether `beginWifiExport` actually opened the SoftAP: reaching the
/// fake proves its exact-complete filter left at least one target.
class _TestWifiExport extends WifiExportService {
  _TestWifiExport()
    : super(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: _noopWrite,
      );

  static Future<void> _noopWrite(List<int> frame) async {}

  int openCalls = 0;

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    openCalls++;
    return WifiEndpoint(
      ssid: 'WiFi-test',
      password: '12345678',
      ip: '192.168.4.1',
      port: 4433,
    );
  }
}
