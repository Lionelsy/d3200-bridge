// Offline micro-benchmarks for the Dart hot paths.
//
// This file lives under tool/ rather than test/ so the normal test discovery
// does not run it. It deliberately uses production test seams that are marked
// @visibleForTesting (an isolated app root, settings/profile overrides and
// the local-facts counters); only that documented seam is exempted here.
//
// ignore_for_file: invalid_use_of_visible_for_testing_member

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/batch_rename_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import 'bench_common.dart';

// ---------------------------------------------------------------------------
// Regression thresholds.
//
// Reference medians were measured on Apple Silicon arm64 with Flutter's debug
// JIT (`flutter test`) on 2026-12-16, one warm-up sample followed by the
// sample count noted at each benchmark. Every bound keeps a 5x margin over
// the measured median so machine-to-machine variation does not fail the gate
// while an order-of-magnitude regression still does.
// ---------------------------------------------------------------------------

// Reference median 0.54 ms (Apple Silicon arm64, Flutter debug JIT,
// 2026-12-16) -> 5x upper bound 2.7 ms.
const double _oggMuxFramesMaxMs = 2.7;
// Reference median 66 ms -> 5x upper bound 330 ms.
const double _oggStreamWriteMaxMs = 330.0;
// Reference median 12,600 MB/s (MB = 1024*1024 bytes) -> 5x lower bound
// 2,520 MB/s.
const double _pcmChunkerMinMbPerSec = 2520.0;
// Reference median 1.6 us/slice -> 5x upper bound 8.0 us/slice.
const double _realtimePlaintextMaxUsPerSlice = 8.0;
// Reference median 2.5 us/slice -> 5x upper bound 12.5 us/slice.
const double _realtimeEncryptedMaxUsPerSlice = 12.5;
// Reference median 1.55 ms -> 5x upper bound 7.75 ms.
const double _localFactsCacheHitMaxMs = 7.75;
// Reference median 2.2 ms -> 5x upper bound 11.0 ms.
const double _localFactsInvalidateMaxMs = 11.0;
// Reference median 315 ms -> 5x upper bound 1,575 ms.
const double _batchRenameOpenMaxMs = 1575.0;
// Reference median 47 ms -> 5x upper bound 235 ms.
const double _batchRenameApplyTemplateMaxMs = 235.0;

late Directory _root;
late String _exportsDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await Directory.systemTemp.createTemp('d3200_bench_');
    AppPaths.debugRootOverride = _root;
    AppSettingsStore.debugFileOverride = File(
      p.join(_root.path, 'app_settings.json'),
    );
    BridgeService.debugProfileFileOverride = File(
      p.join(_root.path, 'audio_profile.json'),
    );
    _exportsDir = p.join(_root.path, AppPaths.appDirName, 'exports');
    await Directory(_exportsDir).create(recursive: true);
  });

  tearDownAll(() async {
    AppPaths.debugRootOverride = null;
    AppSettingsStore.debugFileOverride = null;
    BridgeService.debugProfileFileOverride = null;
    try {
      if (await _root.exists()) await _root.delete(recursive: true);
    } catch (_) {
      // Best effort cleanup of this run's unique temporary root.
    }
  });

  test('median and p95 helpers use the documented definitions', () {
    expect(benchMedian(const [3, 1, 2]), 2);
    expect(benchMedian(const [4, 1, 3, 2]), 2.5);
    // Nearest rank ceil(0.95 * n): n = 20 -> rank 19 -> index 18.
    final twenty = List<double>.generate(20, (i) => (i + 1).toDouble());
    expect(benchP95(twenty), 19);
    // n = 1 -> index 0.
    expect(benchP95(const [7]), 7);
    // n = 100 -> rank 95 -> index 94.
    final hundred = List<double>.generate(100, (i) => (i + 1).toDouble());
    expect(benchP95(hundred), 95);
  });

  test('ogg mux frames', () async {
    final raw = _syntheticFrames(500);
    var last = Uint8List(0);
    await benchRun(
      name: 'ogg_mux_frames_ms',
      unit: 'ms',
      samples: 9,
      warmup: 1,
      maxMedian: _oggMuxFramesMaxMs,
      run: (_) {
        last = OggOpus.muxRawFrames(raw);
      },
      after: (_) => _expectCompleteOgg(last, 'ogg_mux_frames_ms'),
      valueOf: (elapsed) => elapsed.inMicroseconds / 1000.0,
    );
  });

  test('ogg stream write 30 min', () async {
    final source = File(p.join(_root.path, 'bench_30min.opus'));
    final target = File(p.join(_root.path, 'bench_30min_out.ogg'));
    final frames = _syntheticFrames(90000);
    source.writeAsBytesSync(frames, flush: true);
    try {
      await benchRun(
        name: 'ogg_stream_write_30min_ms',
        unit: 'ms',
        samples: 5,
        warmup: 1,
        maxMedian: _oggStreamWriteMaxMs,
        before: (_) async {
          if (await target.exists()) await target.delete();
        },
        run: (_) => OggOpus.writePlayableTo(source.path, target.path),
        after: (_) async {
          expect(
            await target.exists(),
            isTrue,
            reason: 'ogg_stream_write_30min_ms: target missing',
          );
          final length = await target.length();
          final head = await _readRange(target, 0, 64);
          final tailLength = length < _oggTailProbeBytes
              ? length
              : _oggTailProbeBytes;
          final tail = await _readRange(
            target,
            length - tailLength,
            tailLength,
          );
          expect(
            OggOpus.isCompleteOgg(head: head, tail: tail, fileLength: length),
            isTrue,
            reason: 'ogg_stream_write_30min_ms: target is not a complete Ogg',
          );
          await target.delete();
        },
        valueOf: (elapsed) => elapsed.inMicroseconds / 1000.0,
      );
    } finally {
      if (await source.exists()) await source.delete();
      if (await target.exists()) await target.delete();
    }
  });

  test('pcm chunker', () async {
    const inputBytesTarget = 8 * 1024 * 1024;
    const chunkSeconds = 5;
    final input = _syntheticFrames(inputBytesTarget ~/ OggOpus.frameSize);
    final inputMiB = input.length / (1024 * 1024);
    final chunkBytes = chunkSeconds * 32000;
    final expectedComplete = input.length ~/ chunkBytes;
    final expectedTail = input.length % chunkBytes;
    var totalBytes = 0;
    var completeChunks = 0;
    var tailLength = -1;
    var secondFlushReturnedTail = true;
    await benchRun(
      name: 'pcm_chunker_mb_per_sec',
      unit: 'MB/s',
      samples: 7,
      warmup: 1,
      minMedian: _pcmChunkerMinMbPerSec,
      before: (_) {
        totalBytes = 0;
        completeChunks = 0;
        tailLength = -1;
        secondFlushReturnedTail = true;
      },
      run: (_) {
        final chunker = Pcm16Chunker(chunkSeconds: chunkSeconds);
        totalBytes = 0;
        completeChunks = 0;
        for (var offset = 0; offset < input.length; offset += 4096) {
          final end = offset + 4096 <= input.length
              ? offset + 4096
              : input.length;
          final chunks = chunker.add(Uint8List.sublistView(input, offset, end));
          completeChunks += chunks.length;
          for (final chunk in chunks) {
            totalBytes += chunk.length;
          }
        }
        final tail = chunker.flush();
        tailLength = tail == null ? 0 : tail.length;
        totalBytes += tailLength;
        secondFlushReturnedTail = chunker.flush() != null;
      },
      after: (_) {
        expect(
          completeChunks,
          expectedComplete,
          reason: 'pcm_chunker_mb_per_sec: complete chunk count',
        );
        expect(
          tailLength,
          expectedTail,
          reason: 'pcm_chunker_mb_per_sec: tail length',
        );
        expect(
          totalBytes,
          input.length,
          reason: 'pcm_chunker_mb_per_sec: total bytes',
        );
        expect(
          secondFlushReturnedTail,
          isFalse,
          reason: 'pcm_chunker_mb_per_sec: tail returned more than once',
        );
      },
      valueOf: (elapsed) => inputMiB / (elapsed.inMicroseconds / 1000000.0),
    );
  });

  test('realtime slice plaintext', () async {
    await _benchRealtime(
      name: 'realtime_slice_plaintext_us_per_slice',
      fileId: 1900000001,
      encrypted: false,
      maxMedianUsPerSlice: _realtimePlaintextMaxUsPerSlice,
    );
  });

  test('realtime slice encrypted', () async {
    await _benchRealtime(
      name: 'realtime_slice_encrypted_us_per_slice',
      fileId: 1900000002,
      encrypted: true,
      maxMedianUsPerSlice: _realtimeEncryptedMaxUsPerSlice,
    );
  });

  test('local facts cache hit', () async {
    await _resetExportsDir();
    final c = _prepareLocalFacts(200);
    addTearDown(() async {
      c.dispose();
      await _resetExportsDir();
    });
    expect(c.files.length, 200);
    expect(c.unexportedFiles, isEmpty);
    var fileBase = 0;
    var dirBase = 0;
    var probeBase = 0;
    var resultLength = -1;
    await benchRun(
      name: 'local_facts_cache_hit_ms',
      unit: 'ms',
      samples: 9,
      warmup: 1,
      maxMedian: _localFactsCacheHitMaxMs,
      before: (_) {
        fileBase = c.localFileStatCountForTesting;
        dirBase = c.localDirStatCountForTesting;
        probeBase = c.localFileFactsProbeCountForTesting;
      },
      run: (_) {
        resultLength = c.unexportedFiles.length;
      },
      after: (_) {
        expect(
          resultLength,
          0,
          reason:
              'local_facts_cache_hit_ms: all 200 copies must count as local',
        );
        expect(
          c.localFileStatCountForTesting - fileBase,
          0,
          reason: 'local_facts_cache_hit_ms: warm read must not stat files',
        );
        expect(
          c.localDirStatCountForTesting - dirBase,
          1,
          reason:
              'local_facts_cache_hit_ms: warm read stats the directory once',
        );
        expect(
          c.localFileFactsProbeCountForTesting - probeBase,
          200,
          reason: 'local_facts_cache_hit_ms: all rows must be probed',
        );
      },
      valueOf: (elapsed) => elapsed.inMicroseconds / 1000.0,
    );
  });

  test('local facts cache invalidate', () async {
    await _resetExportsDir();
    final c = _prepareLocalFacts(200);
    addTearDown(() async {
      c.dispose();
      await _resetExportsDir();
    });
    expect(c.files.length, 200);
    expect(c.unexportedFiles, isEmpty);
    var fileBase = 0;
    var dirBase = 0;
    var probeBase = 0;
    var resultLength = -1;
    await benchRun(
      name: 'local_facts_cache_invalidate_ms',
      unit: 'ms',
      samples: 7,
      warmup: 1,
      maxMedian: _localFactsInvalidateMaxMs,
      before: (_) {
        c.invalidateLocalFileFactsForTesting();
        fileBase = c.localFileStatCountForTesting;
        dirBase = c.localDirStatCountForTesting;
        probeBase = c.localFileFactsProbeCountForTesting;
      },
      run: (_) {
        resultLength = c.unexportedFiles.length;
      },
      after: (_) {
        expect(
          resultLength,
          0,
          reason:
              'local_facts_cache_invalidate_ms: all 200 copies must count as '
              'local',
        );
        expect(
          c.localFileStatCountForTesting - fileBase,
          200,
          reason: 'local_facts_cache_invalidate_ms: cold rebuild stats all 200 files',
        );
        expect(
          c.localDirStatCountForTesting - dirBase,
          1,
          reason:
              'local_facts_cache_invalidate_ms: cold rebuild stats the '
              'directory once',
        );
        expect(
          c.localFileFactsProbeCountForTesting - probeBase,
          200,
          reason: 'local_facts_cache_invalidate_ms: all rows must be probed',
        );
      },
      valueOf: (elapsed) => elapsed.inMicroseconds / 1000.0,
    );
  });

  testWidgets('batch rename open', (tester) async {
    await _configureWidgetView(tester);
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    final batchDir = Directory(p.join(_root.path, 'batch_rename_open'));
    if (batchDir.existsSync()) batchDir.deleteSync(recursive: true);
    batchDir.createSync(recursive: true);
    final paths = _batchPaths(batchDir, 120);
    await benchRun(
      name: 'batch_rename_open_ms',
      unit: 'ms',
      samples: 7,
      warmup: 1,
      maxMedian: _batchRenameOpenMaxMs,
      before: (_) async {
        await tester.pumpWidget(const SizedBox.shrink());
      },
      run: (_) async {
        await tester.pumpWidget(_batchRenameApp(controller, paths));
        await tester.pump();
      },
      after: (_) {
        expect(
          find.byKey(const ValueKey('batch-rename-dialog')),
          findsOneWidget,
          reason: 'batch_rename_open_ms: dialog missing',
        );
        expect(
          tester.takeException(),
          isNull,
          reason: 'batch_rename_open_ms: build raised an exception',
        );
      },
      valueOf: (elapsed) => elapsed.inMicroseconds / 1000.0,
    );
    for (final path in paths) {
      expect(
        find.byKey(ValueKey('batch-rename-field-$path')),
        findsOneWidget,
        reason: 'batch_rename_open_ms: missing row field for $path',
      );
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('batch rename apply template', (tester) async {
    await _configureWidgetView(tester);
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    final batchDir = Directory(p.join(_root.path, 'batch_rename_template'));
    if (batchDir.existsSync()) batchDir.deleteSync(recursive: true);
    batchDir.createSync(recursive: true);
    final paths = _batchPaths(batchDir, 120);
    const template = '{日期} 会议 {序号:02}';
    VoidCallback? applyTemplate;
    await benchRun(
      name: 'batch_rename_apply_template_ms',
      unit: 'ms',
      samples: 7,
      warmup: 1,
      maxMedian: _batchRenameApplyTemplateMaxMs,
      before: (_) async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(_batchRenameApp(controller, paths));
        await tester.pump();
        final templateField = tester.widget<TextField>(
          find.byKey(const ValueKey('batch-rename-template')),
        );
        templateField.controller!.text = template;
        applyTemplate = tester
            .widget<TextButton>(
              find.byKey(const ValueKey('batch-rename-apply-template')),
            )
            .onPressed;
        expect(applyTemplate, isNotNull);
      },
      run: (_) async {
        applyTemplate!();
        await tester.pump();
      },
      after: (_) {
        expect(
          find.byKey(const ValueKey('batch-rename-dialog')),
          findsOneWidget,
          reason: 'batch_rename_apply_template_ms: dialog missing',
        );
        expect(
          tester.takeException(),
          isNull,
          reason: 'batch_rename_apply_template_ms: build raised an exception',
        );
        final first = _expectedTemplateLabel(paths.first, 1);
        final lastPath = paths.last;
        final last = _expectedTemplateLabel(lastPath, 120);
        final firstField = tester.widget<TextField>(
          find.byKey(ValueKey('batch-rename-field-${paths.first}')),
        );
        final lastField = tester.widget<TextField>(
          find.byKey(ValueKey('batch-rename-field-$lastPath')),
        );
        expect(
          firstField.controller!.text,
          first,
          reason: 'batch_rename_apply_template_ms: first row label',
        );
        expect(
          lastField.controller!.text,
          last,
          reason: 'batch_rename_apply_template_ms: last row label',
        );
        expect(
          find.text('→ ${_idFor(paths.first)}_$first.opus'),
          findsOneWidget,
          reason: 'batch_rename_apply_template_ms: first row preview',
        );
        expect(
          find.text('→ ${_idFor(lastPath)}_$last.opus'),
          findsOneWidget,
          reason: 'batch_rename_apply_template_ms: last row preview',
        );
      },
      valueOf: (elapsed) => elapsed.inMicroseconds / 1000.0,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

// ---------------------------------------------------------------------------
// Fixtures.
// ---------------------------------------------------------------------------

const int _oggTailProbeBytes = 64 * 1024 + 27;

/// Deterministic non-zero synthetic frame payload.
Uint8List _syntheticFrames(int frames) {
  final bytes = Uint8List(frames * OggOpus.frameSize);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = (i * 31 + 7) & 0xFF;
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x4F &&
      bytes[1] == 0x67 &&
      bytes[2] == 0x67 &&
      bytes[3] == 0x53) {
    // Keep the raw frames from starting with the Ogg capture magic.
    bytes[0] = 0xBC;
  }
  return bytes;
}

void _expectCompleteOgg(Uint8List bytes, String name) {
  expect(bytes.length, greaterThan(36), reason: '$name: mux output too short');
  expect(
    bytes[0] == 0x4F &&
        bytes[1] == 0x67 &&
        bytes[2] == 0x67 &&
        bytes[3] == 0x53,
    isTrue,
    reason: '$name: missing OggS magic',
  );
  final tailLength = bytes.length < _oggTailProbeBytes
      ? bytes.length
      : _oggTailProbeBytes;
  final head = Uint8List.sublistView(bytes, 0, 64);
  final tail = Uint8List.sublistView(bytes, bytes.length - tailLength);
  expect(
    OggOpus.isCompleteOgg(head: head, tail: tail, fileLength: bytes.length),
    isTrue,
    reason: '$name: isCompleteOgg rejected the mux output',
  );
}

Future<Uint8List> _readRange(File file, int start, int length) async {
  final raf = await file.open();
  try {
    await raf.setPosition(start);
    return await raf.read(length);
  } finally {
    await raf.close();
  }
}

DecodedPacket _slicePacket(int seq, {required bool plaintext}) {
  final payload = Uint8List(165);
  ByteData.sublistView(payload).setUint32(0, seq, Endian.little);
  payload[4] = 0; // flags
  if (plaintext) {
    payload[5] = 0xbc;
    payload.fillRange(6, payload.length, 0x11);
  } else {
    for (var i = 5; i < payload.length; i++) {
      payload[i] = (seq * 13 + i * 7 + 1) & 0xFF;
    }
  }
  final length = 10 + payload.length;
  final body = <int>[
    0x09,
    0xFF,
    0x00,
    0x00,
    0x01,
    RxCmd.transportType,
    RxCmd.fileSliceId,
    length & 0xFF,
    (length >> 8) & 0xFF,
    ...payload,
  ];
  body.add(ProtocolFrame.checksum(body));
  return DecodedPacket.fromBytes(body);
}

Future<void> _benchRealtime({
  required String name,
  required int fileId,
  required bool encrypted,
  required double maxMedianUsPerSlice,
}) async {
  const groups = 9;
  const perGroup = 1024;
  const payloadBytes = OggOpus.frameSize;
  final packets = StreamController<DecodedPacket>.broadcast(sync: true);
  final crypto = DeviceCrypto();
  final stream = RealtimeBleStream(
    packets: packets.stream,
    write: (_) async {},
    crypto: crypto,
  );
  final exportFile = File(p.join(_exportsDir, '$fileId.opus'));
  var streamDisposed = false;
  var packetsClosed = false;
  try {
    if (encrypted) {
      final key = Uint8List.fromList(
        List<int>.generate(32, (i) => (i * 7 + 13) & 0xFF),
      );
      final nonce = Uint8List.fromList(
        List<int>.generate(12, (i) => (i * 11 + 3) & 0xFF),
      );
      expect(
        crypto.restoreFileDecryptor(
          fileId: '$fileId',
          material: FileDecryptMaterial(key: key, nonce: nonce),
        ),
        isTrue,
        reason: '$name: restoreFileDecryptor rejected the synthetic key',
      );
    }
    await stream.startForFileWithMode(
      fileId,
      mode: encrypted ? RealtimeStartMode.legacy : RealtimeStartMode.fresh,
    );
    expect(stream.state.active, isTrue, reason: '$name: session not active');
    final batches = <List<DecodedPacket>>[
      for (var group = 0; group < groups; group++)
        <DecodedPacket>[
          for (var i = 0; i < perGroup; i++)
            _slicePacket(group * perGroup + i, plaintext: !encrypted),
        ],
    ];
    await benchRun(
      name: name,
      unit: 'us/slice',
      samples: groups,
      warmup: 0,
      maxMedian: maxMedianUsPerSlice,
      run: (sample) {
        final batch = batches[sample];
        for (final packet in batch) {
          packets.add(packet);
        }
      },
      valueOf: (elapsed) => elapsed.inMicroseconds / perGroup,
    );
    expect(
      stream.state.bytesReceived,
      groups * perGroup * payloadBytes,
      reason: '$name: bytesReceived mismatch',
    );
    await stream.dispose();
    streamDisposed = true;
    await packets.close();
    packetsClosed = true;
    expect(
      await exportFile.exists(),
      isTrue,
      reason: '$name: export file missing',
    );
    expect(
      await exportFile.length(),
      groups * perGroup * payloadBytes,
      reason: '$name: export file length mismatch',
    );
  } finally {
    if (!streamDisposed) {
      try {
        await stream.dispose();
      } catch (_) {}
    }
    if (!packetsClosed) {
      try {
        await packets.close();
      } catch (_) {}
    }
    try {
      if (await exportFile.exists()) await exportFile.delete();
    } catch (_) {}
    final quarantine = Directory(p.join(_exportsDir, '.quarantine'));
    try {
      if (await quarantine.exists()) await quarantine.delete(recursive: true);
    } catch (_) {}
  }
}

Future<void> _resetExportsDir() async {
  final dir = Directory(_exportsDir);
  if (await dir.exists()) await dir.delete(recursive: true);
  await dir.create(recursive: true);
}

RecorderController _prepareLocalFacts(int count) {
  final c = RecorderController(loadPersistedState: false);
  final entries = <OfflineFileEntry>[];
  for (var i = 0; i < count; i++) {
    final id = 1800000100 + i;
    final file = File(p.join(_exportsDir, '$id.opus'));
    file.writeAsBytesSync(Uint8List(OggOpus.frameSize), flush: true);
    entries.add(
      OfflineFileEntry(
        fileId: id,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      ),
    );
    c.localPathsByFileId[id] = file.path;
  }
  c.files = entries;
  return c;
}

List<String> _batchPaths(Directory dir, int count) => <String>[
  for (var i = 0; i < count; i++)
    p.join(dir.path, '${1800000000 + i}_Alpha.opus'),
];

Future<void> _configureWidgetView(WidgetTester tester) async {
  tester.view.physicalSize = const Size(900, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Widget _batchRenameApp(RecorderController controller, List<String> paths) {
  return ChangeNotifierProvider<RecorderController>.value(
    value: controller,
    child: MaterialApp(
      theme: AppTheme.light,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: child!,
      ),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 720,
            height: 720,
            child: BatchRenameDialog(paths: paths),
          ),
        ),
      ),
    ),
  );
}

String _fileNameFor(String path) => path.split('/').last;

int _idFor(String path) {
  final name = _fileNameFor(path);
  final underscore = name.indexOf('_');
  return int.parse(name.substring(0, underscore));
}

String _dateForFileId(int id) {
  final value = DateTime.fromMillisecondsSinceEpoch(id * 1000);
  return '${value.year.toString().padLeft(4, '0')}-'
      '${value.month.toString().padLeft(2, '0')}-'
      '${value.day.toString().padLeft(2, '0')}';
}

String _expectedTemplateLabel(String path, int sequence) {
  final id = _idFor(path);
  return '${_dateForFileId(id)} 会议 ${sequence.toString().padLeft(2, '0')}';
}
