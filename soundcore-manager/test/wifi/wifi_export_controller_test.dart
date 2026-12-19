// Wi-Fi export verified-state contract.
//
// The Files UI may only present `wifiExportSavedPaths` as saved; the service's
// raw `savedPaths` is untrusted until the controller converts and byte-verifies
// every file. These tests drive the real controller with a fake Wi-Fi service
// (no socket, no device).

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _FakeWifi wifi;
  late _FakeBle ble;
  late RecorderController c;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('anker-wifi-export-');
    wifi = _FakeWifi();
    ble = _FakeBle();
    c = RecorderController(loadPersistedState: false, ble: ble, wifi: wifi);
    c
      ..connected = true
      ..encryptReady = true;
  });

  tearDown(() async {
    c.dispose();
    await wifi.close();
    await ble.dispose();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<String> wav(int fileId, {int durationMs = 20}) async {
    final file = File('${dir.path}/$fileId.wav');
    await file.writeAsBytes(_wavBytes(durationMs));
    return file.path;
  }

  Future<WifiEndpoint?> begin(int fileId, int sizeBytes) async {
    c.files = [OfflineFileEntry(fileId: fileId, sizeBytes: sizeBytes)];
    final ep = await c.beginWifiExport();
    await pumpEventQueue();
    return ep;
  }

  test(
    'all verified files are registered and dominant over raw paths',
    () async {
      const id = 1783917051;
      final path = await wav(id);
      wifi.rawPaths = [path];
      expect(await begin(id, 20), isNotNull);

      final paths = await c.continueWifiExport();

      expect(paths, [path]);
      expect(c.wifiExportVerified, isTrue);
      expect(c.wifiExportSavedPaths, [path]);
      expect(c.wifiExportRejectedPaths, isEmpty);
      expect(c.exportProgress.phase, ExportPhase.done);
      expect(c.exportProgress.message, '已导出 1 个完整文件');
      expect(c.exportProgress.savedPaths, [path]);
      expect(c.exportProgress.error, isNull);
      expect(c.exportedPaths, contains(path));
      expect(c.localPathFor(id), path);
      expect(c.errorMessage, isNull);
      expect(c.phase, AppPhase.ready);
    },
  );

  test(
    'a truncated file stays rejected while the complete one is saved',
    () async {
      const okId = 1783917051;
      const badId = 1783917052;
      final ok = await wav(okId);
      final bad = await wav(badId, durationMs: 10); // manifest says 40 ms
      wifi.rawPaths = [ok, bad];
      await begin(okId, 20);
      c.files = [
        OfflineFileEntry(fileId: okId, sizeBytes: 20),
        OfflineFileEntry(fileId: badId, sizeBytes: 40),
      ];
      await pumpEventQueue();

      final paths = await c.continueWifiExport();

      expect(paths, [ok]);
      expect(c.wifiExportVerified, isTrue);
      expect(c.wifiExportSavedPaths, [ok]);
      expect(c.wifiExportRejectedPaths, contains('$badId.wav'));
      expect(c.exportProgress.savedPaths, [ok]);
      expect(c.exportProgress.phase, ExportPhase.done);
      expect(c.exportProgress.error, contains('未通过完整性校验'));
      expect(c.errorMessage, contains('未通过完整性校验'));
      expect(c.exportedPaths, contains(ok));
      expect(c.exportedPaths, isNot(contains(bad)));
      expect(c.localPathFor(badId), isNull);
    },
  );

  test('an all-rejected transfer is an error with no saved paths', () async {
    const id = 1783917051;
    final bad = await wav(id, durationMs: 10);
    wifi.rawPaths = [bad];
    await begin(id, 20);

    final paths = await c.continueWifiExport();

    expect(paths, isEmpty);
    expect(c.wifiExportVerified, isTrue);
    expect(c.wifiExportSavedPaths, isEmpty);
    expect(c.wifiExportRejectedPaths, contains('$id.wav'));
    expect(c.exportProgress.phase, ExportPhase.error);
    expect(c.exportProgress.savedPaths, isEmpty);
    expect(c.exportProgress.error, isNotNull);
    expect(c.errorMessage, isNotNull);
    expect(c.exportedPaths, isNot(contains(bad)));
  });

  test(
    'a thrown transfer never leaves unverified paths looking saved',
    () async {
      const id = 1783917051;
      final path = await wav(id);
      wifi.rawPaths = [path];
      wifi.transferError = StateError('网络中断');
      await begin(id, 20);

      final paths = await c.continueWifiExport();

      expect(paths, isEmpty);
      expect(c.wifiExportVerified, isTrue);
      expect(c.wifiExportSavedPaths, isEmpty);
      expect(c.wifiExportRejectedPaths, isEmpty);
      expect(c.exportProgress.phase, ExportPhase.error);
      expect(c.exportProgress.savedPaths, isEmpty);
      const expected = '网络中断。请保持设备靠近电脑后重新导出。';
      expect(c.exportProgress.error, expected);
      expect(c.errorMessage, expected);
      expect(c.exportProgress.error, contains('网络中断'));
      expect(c.exportProgress.error, contains('重新导出'));
      expect(c.exportProgress.error, isNot(contains('Bad state')));
      expect(c.exportProgress.message, '导出失败');
      expect(c.exportedPaths, isNot(contains(path)));
      expect(c.phase, AppPhase.ready);
    },
  );

  test('a raw WebSocket failure never reaches the join sheet', () async {
    const id = 1783917051;
    await begin(id, 20);
    wifi.transferError = Exception(
      'WebSocket connect failed: SocketException: Connection refused',
    );

    await c.continueWifiExport();

    expect(c.exportProgress.error, contains('无法连接设备热点'));
    expect(c.exportProgress.error, contains('重新导出'));
    expect(c.exportProgress.error, isNot(contains('WebSocket')));
    expect(c.exportProgress.error, isNot(contains('SocketException')));
    expect(c.errorMessage, c.exportProgress.error);
  });

  test(
    'a SoftAP failure writes the same copy to banner and join sheet',
    () async {
      const id = 1783917051;
      c.files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
      wifi.openSoftApError = TimeoutException('no 1A05 reply');

      final ep = await c.beginWifiExport();

      expect(ep, isNull);
      const expected = '导出超时。请确认设备热点仍可连接后重新导出。';
      expect(c.errorMessage, expected);
      expect(c.exportProgress.error, expected);
      expect(c.exportProgress.phase, ExportPhase.error);
      expect(c.statusMessage, isNull);
      expect(c.errorMessage, isNot(contains('TimeoutException')));
      expect(c.phase, AppPhase.ready);
    },
  );

  test('cancel clears the verified snapshot without a stale success', () async {
    const id = 1783917051;
    await begin(id, 20);
    expect(c.exportProgress.phase, ExportPhase.awaitJoin);

    await c.cancelWifiExport();
    await pumpEventQueue();

    expect(c.wifiExportVerified, isFalse);
    expect(c.wifiExportSavedPaths, isEmpty);
    expect(c.wifiExportRejectedPaths, isEmpty);
    expect(c.exportProgress.phase, ExportPhase.idle);
    expect(c.statusMessage, '已取消导出');
    expect(c.errorMessage, isNull);
    expect(wifi.cancelCalls, 1);
  });

  test('begin refuses when there is nothing left to export', () async {
    c.files = [];
    final ep = await c.beginWifiExport();
    expect(ep, isNull);
    expect(c.errorMessage, '所有录音均已导出');
    expect(c.exportProgress.phase, ExportPhase.idle);
    expect(c.wifiExportVerified, isFalse);
  });

  // Storage-format policy (default): a byte-complete raw `.opus` is saved as
  // is. No conversion runs, so even undecodable bytes cannot produce the
  // "WAV 转码失败" copy or a rejected-list entry; the raw file is the result.
  test('默认策略下 Wi-Fi 导出不转码', () async {
    const id = 1783917062;
    // Same undecodable shape as the case below (`OggS` at offset 0), but this
    // controller keeps `autoGenerateWav` at its default off.
    final corrupt = File('${dir.path}/$id.opus');
    await corrupt.writeAsBytes(
      Uint8List(160)..setRange(0, 4, 'OggS'.codeUnits),
    );
    expect(await corrupt.length(), 160, reason: 'one 20 ms payload frame');
    wifi.rawPaths = [corrupt.path];
    await begin(id, 20);

    final paths = await c.continueWifiExport();

    expect(paths, [corrupt.path]);
    expect(c.wifiExportSavedPaths, [corrupt.path]);
    expect(c.wifiExportRejectedPaths, isEmpty);
    expect(c.errorMessage, isNull);
    expect(c.exportProgress.error, isNull);
    expect(c.exportProgress.phase, ExportPhase.done);
    expect(File('${dir.path}/$id.wav').existsSync(), isFalse);
  });

  // Regression: a corrupt `.opus` makes `_convertExportToWav` throw.
  // The exception (`StateError` / `Bad state`, full path, stack) is diagnosis
  // and belongs in `logAppError`; `errorMessage`, `exportProgress.error` and
  // `wifiExportRejectedPaths` may only carry a fixed reason + action and the
  // file's base name.
  test(
    'a corrupt .opus conversion failure keeps the exception out of user copy',
    () async {
      const id = 1783917061;
      // OggS makes OpusWave take the "already containerised, not raw frames"
      // branch and throw `StateError('需要原始 Opus 帧')` before touching the
      // output. Exactly 160 B = one 20 ms payload frame, so the raw `.opus`
      // still verifies and the only failure under test is the WAV conversion.
      final corrupt = File('${dir.path}/$id.opus');
      await corrupt.writeAsBytes(
        Uint8List(160)..setRange(0, 4, 'OggS'.codeUnits),
      );
      expect(await corrupt.length(), 160, reason: 'one 20 ms payload frame');
      wifi.rawPaths = [corrupt.path];
      // This case is about a conversion that really runs and fails: keep the
      // automatic-WAV opt-in on so the default policy does not skip it.
      c.autoGenerateWav = true;
      await begin(id, 20);

      // `logAppError` prints in every mode; capture that diagnostic channel.
      // Release-mode file writes are covered by app_log_test.dart.
      final logs = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      final paths = await c.continueWifiExport();

      // Existing semantics: a byte-complete raw `.opus` is still the playable
      // fallback, so the export itself completes.
      expect(paths, [corrupt.path]);
      expect(c.wifiExportSavedPaths, [corrupt.path]);
      expect(c.exportProgress.phase, ExportPhase.done);

      const expected = 'WAV 转码失败，请重新导出。';
      expect(c.errorMessage, expected);
      expect(c.exportProgress.error, expected);

      void expectCleanUserCopy(String label, String? field) {
        expect(field, isNotNull, reason: label);
        for (final marker in <String>[
          'Bad state',
          'StateError',
          'Exception',
          '#0',
          '.dart:',
          dir.path,
          '$id.opus',
        ]) {
          expect(field, isNot(contains(marker)), reason: '$label: $marker');
        }
        expect(field, contains('重新导出'), reason: label);
      }

      expectCleanUserCopy('errorMessage', c.errorMessage);
      expectCleanUserCopy('exportProgress.error', c.exportProgress.error);

      // The rejected list answers "which file", not "why": base name only.
      expect(c.wifiExportRejectedPaths, ['$id.opus']);
      for (final marker in <String>[
        'Bad state',
        'StateError',
        'Exception',
        '需要原始 Opus 帧',
        dir.path,
      ]) {
        expect(
          c.wifiExportRejectedPaths.single,
          isNot(contains(marker)),
          reason: marker,
        );
      }

      // The original exception is not swallowed: it reaches the app log with
      // the full path and the raw `StateError` text for a bug report.
      final appLog = logs
          .where((line) => line.contains('[App] WAV 转码失败'))
          .toList();
      expect(appLog, hasLength(1), reason: 'the cause is logged once');
      expect(appLog.single, contains(corrupt.path));
      expect(appLog.single, contains('Bad state'));
      expect(appLog.single, contains('需要原始 Opus 帧'));
    },
  );
}

Uint8List _wavBytes(int durationMs) {
  const sampleRate = 48000;
  const channels = 1;
  const bits = 16;
  const byteRate = sampleRate * channels * bits ~/ 8; // 96000
  final dataLength = byteRate * durationMs ~/ 1000;
  final data = ByteData(44 + dataLength);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, channels, Endian.little);
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, byteRate, Endian.little);
  data.setUint16(32, channels * bits ~/ 8, Endian.little);
  data.setUint16(34, bits, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, dataLength, Endian.little);
  return data.buffer.asUint8List();
}

class _FakeWifi extends WifiExportService {
  _FakeWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final _progress = StreamController<ExportProgress>.broadcast();
  List<String> rawPaths = const [];
  Object? transferError;
  Object? openSoftApError;
  int cancelCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  void _emit(ExportProgress p) {
    _progress.add(p);
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = Duration.zero,
    Future<void> Function()? onConfigured,
  }) async {
    final failure = openSoftApError;
    if (failure != null) throw failure;
    _emit(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '设备热点启动中…',
        ssid: endpoint.ssid,
        password: endpoint.password,
        endpoint: endpoint,
      ),
    );
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    final failure = transferError;
    if (failure != null) throw failure;
    return rawPaths;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _emit(ExportProgress(phase: ExportPhase.idle, message: '已取消导出'));
  }

  Future<void> close() => _progress.close();
}

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final _scan = StreamController<List<ScannedDevice>>.broadcast();

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<bool> get connectionState => _connection.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => _scan.stream;
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => true;
  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
    await _scan.close();
  }
}
