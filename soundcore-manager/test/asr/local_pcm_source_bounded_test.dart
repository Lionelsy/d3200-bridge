// Bounded local PCM source, segmenter and packaging contracts.
//
// Pins the streaming decode API (LocalPcm16File / LocalPcm16Source,
// Pcm16FixedChunker, Pcm16BoundedSegmenter), the empty-WAV behavior, the
// byte-for-byte parity with the legacy whole-buffer splitters, and the
// bounded multipart packaging (small synchronous vs large worker isolate).
//
// All audio is synthetic and written incrementally to temporary files; no
// network is used.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_packaging.dart';
import 'package:anker_recorder/platform/asr_pcm_source.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_lfasr_adapter.dart'
    show splitPcm16kForIat;
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_adapter.dart'
    show AsrDoubaoAdapter;

final AppLocalizations _zh = lookupAppLocalizations(const Locale('zh'));

const int _writeChunk = 65536;

/// Deterministic synthetic byte at [index] for [seed].
int _byteAt(int index, int seed) =>
    (index * 29 + seed * 17 + (index >> 5)) & 0xFF;

Uint8List _wavHeader(int sampleRate, int dataBytes, {String dataTag = 'data'}) {
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, dataTag);
  header.setUint32(40, dataBytes, Endian.little);
  return header.buffer.asUint8List();
}

/// Writes a 44-byte header plus payload in at most 64 KiB writes.
Future<void> _writeWavIncremental(
  String path, {
  required int sampleRate,
  required int dataBytes,
  required int Function(int index) byteAt,
}) async {
  final sink = await File(path).open(mode: FileMode.write);
  try {
    await sink.writeFrom(_wavHeader(sampleRate, dataBytes));
    var written = 0;
    while (written < dataBytes) {
      final n = math.min(_writeChunk, dataBytes - written);
      final chunk = Uint8List(n);
      for (var i = 0; i < n; i++) {
        chunk[i] = byteAt(written + i);
      }
      await sink.writeFrom(chunk);
      written += n;
    }
  } finally {
    await sink.close();
  }
}

/// Writes a 44-byte header plus an existing PCM buffer in <=64 KiB writes.
void _writeWavFromPcm(String path, List<int> pcm, {required int sampleRate}) {
  final bytes = pcm is Uint8List ? pcm : Uint8List.fromList(pcm);
  final sink = File(path).openSync(mode: FileMode.write);
  try {
    sink.writeFromSync(_wavHeader(sampleRate, bytes.length));
    for (var offset = 0; offset < bytes.length; offset += _writeChunk) {
      final end = math.min(offset + _writeChunk, bytes.length);
      sink.writeFromSync(Uint8List.sublistView(bytes, offset, end));
    }
  } finally {
    sink.closeSync();
  }
}

void _writeRaw(String path, List<int> bytes) {
  File(path).writeAsBytesSync(bytes, flush: true);
}

Uint8List _expected16k(
  int sampleRate,
  int dataBytes,
  int Function(int index) byteAt,
) {
  final raw = Uint8List(dataBytes);
  for (var i = 0; i < raw.length; i++) {
    raw[i] = byteAt(i);
  }
  if (sampleRate == 16000) {
    final usable = dataBytes - (dataBytes % 2);
    return Uint8List.sublistView(raw, 0, usable);
  }
  final down = AsrDownsampler48to16();
  final out = BytesBuilder(copy: false);
  for (var offset = 0; offset < raw.length; offset += _writeChunk) {
    final end = math.min(offset + _writeChunk, raw.length);
    out.add(down.process(Uint8List.sublistView(raw, offset, end)));
  }
  return out.takeBytes();
}

Future<Uint8List> _drainSource(
  LocalPcm16Source source, {
  int maxBytes = 65536,
}) async {
  final out = BytesBuilder(copy: false);
  while (true) {
    final List<int>? chunk = await source.read(maxBytes: maxBytes);
    if (chunk == null) break;
    expect(chunk.length, lessThanOrEqualTo(maxBytes));
    expect(chunk.length.isEven, isTrue, reason: 'PCM16 output is sample aligned');
    out.add(chunk);
  }
  return out.takeBytes();
}

bool _bytesEqual(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

/// Scripted Opus frame decoder (the host test runner has no Opus codec).
class _ScriptedDecoder implements PcmFrameDecoder {
  _ScriptedDecoder({this.returnNull = false});

  static const int framePcmBytes = 1920;

  final bool returnNull;
  final List<int> frameLengths = <int>[];
  int calls = 0;

  @override
  Uint8List? decodeFrame(Uint8List frame) {
    calls++;
    frameLengths.add(frame.length);
    if (returnNull) return null;
    final out = Uint8List(framePcmBytes);
    for (var i = 0; i < out.length; i++) {
      out[i] = (i * 7 + calls * 13) & 0xFF;
    }
    return out;
  }

  @override
  void dispose() {}
}

Uint8List _scriptedDecoded48k(int frames) {
  final out = Uint8List(frames * _ScriptedDecoder.framePcmBytes);
  for (var frame = 1; frame <= frames; frame++) {
    final base = (frame - 1) * _ScriptedDecoder.framePcmBytes;
    for (var i = 0; i < _ScriptedDecoder.framePcmBytes; i++) {
      out[base + i] = (i * 7 + frame * 13) & 0xFF;
    }
  }
  return out;
}

/// Builds one 16 kHz PCM buffer from frame layout: speech frames carry a
/// deterministic ramp, silent frames are zero PCM16 samples.
Uint8List _layoutPcm({
  required int totalBytes,
  required List<int> silentFrames,
  int frameBytes = 1280,
  int speechAmplitude = 1200,
}) {
  final silent = silentFrames.toSet();
  final pcm = Uint8List(totalBytes);
  final view = ByteData.sublistView(pcm);
  final frameCount = (totalBytes + frameBytes - 1) ~/ frameBytes;
  for (var frame = 0; frame < frameCount; frame++) {
    final start = frame * frameBytes;
    final end = math.min(start + frameBytes, totalBytes);
    if (silent.contains(frame)) continue;
    for (var pos = start; pos + 1 < end; pos += 2) {
      final sampleIndex = (pos - start) ~/ 2;
      final value = ((sampleIndex % 32) - 16) * speechAmplitude;
      view.setInt16(pos, value, Endian.little);
    }
  }
  return pcm;
}

Future<List<Uint8List>> _drainSegmenter(
  LocalPcm16Source source, {
  required int maxSeconds,
  required int lookbackSeconds,
  required int frameBytes,
  int? silenceThresholdRms,
}) async {
  final segmenter = Pcm16BoundedSegmenter(
    source,
    maxSeconds: maxSeconds,
    lookbackSeconds: lookbackSeconds,
    frameBytes: frameBytes,
    silenceThresholdRms: silenceThresholdRms,
  );
  final segments = <Uint8List>[];
  while (true) {
    final List<int>? segment = await segmenter.nextSegment();
    if (segment == null) break;
    expect(
      segment.length,
      lessThanOrEqualTo(maxSeconds * 32000),
      reason: 'a segment never exceeds maxSeconds of 16 kHz PCM16',
    );
    segments.add(Uint8List.fromList(segment));
  }
  expect(segmenter.completedBytes, segments.fold<int>(0, (a, b) => a + b.length));
  return segments;
}

Future<List<Uint8List>> _drainChunker(
  LocalPcm16Source source,
  int chunkBytes,
) async {
  final chunker = Pcm16FixedChunker(source, chunkBytes: chunkBytes);
  final chunks = <Uint8List>[];
  while (true) {
    final List<int>? chunk = await chunker.nextChunk();
    if (chunk == null) break;
    chunks.add(Uint8List.fromList(chunk));
  }
  expect(chunker.completedBytes, chunks.fold<int>(0, (a, b) => a + b.length));
  return chunks;
}

List<Uint8List> _legacyChunks(List<int> pcm, int chunkBytes) {
  final out = <Uint8List>[];
  for (var offset = 0; offset < pcm.length; offset += chunkBytes) {
    final end = math.min(offset + chunkBytes, pcm.length);
    out.add(Uint8List.fromList(pcm.sublist(offset, end)));
  }
  return out;
}

void _expectChunksEqual(List<Uint8List> actual, List<Uint8List> expected, String label) {
  expect(actual.length, expected.length, reason: '$label chunk count');
  for (var i = 0; i < expected.length; i++) {
    expect(
      _bytesEqual(actual[i], expected[i]),
      isTrue,
      reason: '$label chunk $i bytes (actual ${actual[i].length}, expected ${expected[i].length})',
    );
  }
}

/// Small multipart splitter for equality assertions against sync builders.
({Map<String, String> fields, Uint8List file}) _parseMultipartBody(
  List<int> body,
  String boundary,
) {
  final text = String.fromCharCodes(body);
  final fields = <String, String>{};
  var file = Uint8List(0);
  for (final raw in text.split('--$boundary')) {
    if (raw.startsWith('--')) continue;
    var segment = raw;
    if (segment.startsWith('\r\n')) segment = segment.substring(2);
    if (segment.endsWith('\r\n')) {
      segment = segment.substring(0, segment.length - 2);
    }
    if (segment.isEmpty) continue;
    final headerEnd = segment.indexOf('\r\n\r\n');
    if (headerEnd < 0) continue;
    final headerBlock = segment.substring(0, headerEnd);
    final nameMatch = RegExp(r'name="([^"]*)"').firstMatch(headerBlock);
    if (nameMatch == null) continue;
    final bytes = segment
        .substring(headerEnd + 4)
        .codeUnits
        .map((unit) => unit & 0xFF)
        .toList(growable: false);
    if (nameMatch.group(1) == 'file') {
      file = Uint8List.fromList(bytes);
    } else {
      fields[nameMatch.group(1)!] = String.fromCharCodes(bytes);
    }
  }
  return (fields: fields, file: file);
}

class _NoopBle extends FakeBleServiceBase {
  _NoopBle() : super(connectedFlag: false);

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tempDir;
  late AppTestRoot appRoot;

  setUpAll(() async {
    appRoot = await installAppTestRoot('anker_pcm_source_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(appRoot);
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('anker_pcm_source_work_');
  });

  tearDown(() async {
    try {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  group('LocalPcm16File WAV', () {
    test('pcm16Bytes matches drained source bytes for 16k and 48k even and odd lengths', () async {
      final cases = <({int sampleRate, int dataBytes, int seed})>[
        (sampleRate: 16000, dataBytes: 48000, seed: 1),
        (sampleRate: 16000, dataBytes: 48001, seed: 2),
        (sampleRate: 48000, dataBytes: 144000, seed: 3),
        (sampleRate: 48000, dataBytes: 144001, seed: 4),
        (sampleRate: 48000, dataBytes: 144002, seed: 5),
      ];
      for (final item in cases) {
        final path = p.join(
          tempDir.path,
          'wav_${item.sampleRate}_${item.dataBytes}.wav',
        );
        await _writeWavIncremental(
          path,
          sampleRate: item.sampleRate,
          dataBytes: item.dataBytes,
          byteAt: (i) => _byteAt(i, item.seed),
        );
        final file = await LocalPcm16File.open(path);
        expect(file.path, path);
        expect(file.sampleRate, item.sampleRate);
        expect(file.inputBytes, item.dataBytes);
        expect(file.isEmptyAudio, isFalse);
        final expected = _expected16k(
          item.sampleRate,
          item.dataBytes,
          (i) => _byteAt(i, item.seed),
        );
        expect(file.knownPcm16Bytes, expected.length);
        expect(await file.pcm16Bytes(), expected.length);
        expect(
          await file.pcm16Bytes(),
          expected.length,
          reason: 'pcm16Bytes is memoized',
        );
        final source = await file.open();
        expect(source.inputBytes, item.dataBytes);
        final drained = await _drainSource(source);
        if (item.dataBytes.isEven) {
          expect(source.consumedBytes, item.dataBytes);
          expect(source.fraction, closeTo(1.0, 1e-9));
        } else {
          expect(source.consumedBytes, inInclusiveRange(item.dataBytes - 1, item.dataBytes));
          expect(source.fraction, greaterThan(0.99));
        }
        await source.close();
        expect(
          _bytesEqual(drained, expected),
          isTrue,
          reason: 'drained bytes for ${item.sampleRate} Hz / ${item.dataBytes} B',
        );
      }
    });

    test('chunked read with 4096 and 65536 byte reads equals whole-file downsampled bytes', () async {
      final cases = <({int sampleRate, int dataBytes, int seed})>[
        (sampleRate: 16000, dataBytes: 48001, seed: 11),
        (sampleRate: 48000, dataBytes: 144001, seed: 12),
        (sampleRate: 48000, dataBytes: 144002, seed: 13),
      ];
      for (final item in cases) {
        final path = p.join(
          tempDir.path,
          'chunked_${item.sampleRate}_${item.dataBytes}.wav',
        );
        await _writeWavIncremental(
          path,
          sampleRate: item.sampleRate,
          dataBytes: item.dataBytes,
          byteAt: (i) => _byteAt(i, item.seed),
        );
        final expected = _expected16k(
          item.sampleRate,
          item.dataBytes,
          (i) => _byteAt(i, item.seed),
        );
        for (final maxBytes in const <int>[4096, 65536]) {
          final file = await LocalPcm16File.open(path);
          final source = await file.open();
          final fractions = <double>[];
          final out = BytesBuilder(copy: false);
          while (true) {
            final List<int>? chunk = await source.read(maxBytes: maxBytes);
            if (chunk == null) break;
            expect(chunk.length, lessThanOrEqualTo(maxBytes));
            expect(chunk.length.isEven, isTrue);
            out.add(chunk);
            fractions.add(source.fraction);
            expect(source.fraction, inInclusiveRange(0.0, 1.0));
          }
          for (var i = 1; i < fractions.length; i++) {
            expect(fractions[i], greaterThanOrEqualTo(fractions[i - 1]));
          }
          await source.close();
          expect(
            _bytesEqual(out.takeBytes(), expected),
            isTrue,
            reason:
                'chunked read maxBytes=$maxBytes for ${item.sampleRate} Hz / ${item.dataBytes} B',
          );
        }
      }
    });

    test('over-declared WAV data length stays clamped to the available bytes', () async {
      final path = p.join(tempDir.path, 'over_declared.wav');
      final payload = Uint8List(1000);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = _byteAt(i, 21);
      }
      final header = _wavHeader(16000, 99999);
      _writeRaw(path, <int>[...header, ...payload]);
      final file = await LocalPcm16File.open(path);
      expect(file.knownPcm16Bytes, 1000);
      expect(await file.pcm16Bytes(), 1000);
      final source = await file.open();
      final drained = await _drainSource(source);
      await source.close();
      expect(_bytesEqual(drained, payload), isTrue);
    });
  });

  group('LocalPcm16File empty WAV', () {
    test('valid WAV with clamped dataLength zero is an empty source', () async {
      final cases = <({int sampleRate, int declared, int fileBytes})>[
        (sampleRate: 16000, declared: 0, fileBytes: 44),
        (sampleRate: 48000, declared: 0, fileBytes: 44),
        (sampleRate: 16000, declared: 64000, fileBytes: 44),
        (sampleRate: 48000, declared: 96000, fileBytes: 44),
      ];
      for (final item in cases) {
        final path = p.join(
          tempDir.path,
          'empty_${item.sampleRate}_${item.declared}.wav',
        );
        final header = _wavHeader(item.sampleRate, item.declared);
        _writeRaw(path, header.sublist(0, item.fileBytes));
        final file = await LocalPcm16File.open(path);
        expect(file.isEmptyAudio, isTrue, reason: path);
        expect(file.knownPcm16Bytes, 0);
        expect(await file.pcm16Bytes(), 0);
        final source = await file.open();
        expect(await source.read(), isNull, reason: 'immediate EOF');
        expect(source.consumedBytes, 0);
        expect(await source.read(maxBytes: 4096), isNull);
        await source.close();
        await file.verifyUnchanged();

        var runCalls = 0;
        final text = await const LocalTranscriptionService().transcribeBounded(
          path: path,
          run: (file, callbacks) async {
            runCalls++;
            return 'must-not-run';
          },
        );
        expect(text, '');
        expect(runCalls, 0, reason: 'empty audio returns before invoking run');

        // The baseline stat check still applies to an empty source.
        File(path).writeAsBytesSync(<int>[0], mode: FileMode.append, flush: true);
        await expectLater(
          file.verifyUnchanged(),
          throwsA(
            isA<LocalTranscriptionFailure>().having(
              (error) => error.message,
              'message',
              _zh.asrLocalFileChanged,
            ),
          ),
        );
      }
    });

    test('controller run on an empty WAV fails with the empty transcription message', () async {
      final profileDir = await Directory.systemTemp.createTemp(
        'anker_pcm_source_profiles_',
      );
      addTearDown(() async {
        try {
          await profileDir.delete(recursive: true);
        } catch (_) {}
      });
      AsrSecretSaveJournal.debugFileOverride = File(
        p.join(profileDir.path, 'asr_secret_save.json'),
      );
      addTearDown(() async {
        AsrSecretSaveJournal.debugFileOverride = null;
        await AsrProfileStore.debugDrainPendingWrites();
      });
      final store = AsrProfileStore(
        fileResolver: () async => File(p.join(profileDir.path, 'asr_profiles.json')),
        legacyFileResolver: () async =>
            File(p.join(profileDir.path, 'asr_settings.json')),
      );
      final memory = MemoryAsrSecretBundleStore();
      await memory.write(const AsrSecretBundle(apiKey: 'sk-profile'));
      final profile = AsrProfile(
        id: 'p_infer01',
        label: 'Inference',
        provider: AsrProviderIds.openAi,
        baseUrl: 'http://127.0.0.1:9',
        model: 'test-model',
        language: 'zh',
        mode: AsrMode.batch,
        secretRef: AsrSecretRefs.memory('p_infer01'),
      );
      await store.save(
        AsrProfilesDocument(activeProfileId: profile.id, profiles: <AsrProfile>[profile]),
      );
      final journal = const AsrSecretSaveJournal();
      final service = AsrService.forTesting(
        settingsLoader: () async => const AsrSettings(),
        settingsSaver: (_) async {},
        secretStore: MemoryAsrSecretStore(),
        profileStore: store,
        profileTransaction: AsrProfileTransaction(
          profileStore: store,
          journal: journal,
        ),
        profileSecretStore: memory,
        saveJournal: journal,
        pcmPort: 0,
        httpClient: RecordingHttpClient(),
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      final controller = RecorderController(
        ble: _NoopBle(),
        loadPersistedState: false,
        asrService: service,
        persistedDeviceLoader: () async => (bound: false, device: null, info: null),
        audioProfileSink: (_) async {},
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      );
      addTearDown(controller.dispose);
      await controller.loadAsrProfiles();
      await appRoot.exportsDir.create(recursive: true);

      for (final item in <({int sampleRate, int id})>[
        (sampleRate: 16000, id: 8101),
        (sampleRate: 48000, id: 8102),
      ]) {
        final path = p.join(
          appRoot.exportsDir.path,
          '${item.id}_empty.wav',
        );
        _writeRaw(path, _wavHeader(item.sampleRate, 0));
        final outcome = await controller.transcribeLocalExport(path);
        expect(outcome.status, LocalTranscriptionStatus.failed);
        expect(outcome.message, _zh.errorTranscriptionEmpty);
        expect(controller.transcriptsByFileId[item.id], isNull);
        expect(controller.transcriptsByPath[path], isNull);
        expect(controller.localTranscription.value, isNull);
      }
    });
  });

  group('LocalPcm16File Opus', () {
    test('Opus pcm16Bytes count equals drained bytes, open is reusable, short tail decoded', () async {
      final path = p.join(tempDir.path, 'take_ok.opus');
      final tail = Uint8List.fromList(<int>[0x11, 0x22, 0x33, 0x44, 0x55]);
      File(path).writeAsBytesSync(<int>[...opusPayload(3), ...tail], flush: true);
      final decoders = <_ScriptedDecoder>[];
      _ScriptedDecoder makeDecoder() {
        final decoder = _ScriptedDecoder();
        decoders.add(decoder);
        return decoder;
      }

      late LocalPcm16File captured;
      final text = await LocalTranscriptionService(
        decoderFactory: makeDecoder,
      ).transcribeBounded(
        path: path,
        run: (file, callbacks) async {
          captured = file;
          return 'opus-ok';
        },
      );
      expect(text, 'opus-ok');
      expect(captured.sampleRate, 48000);
      expect(captured.inputBytes, 3 * opusFrameBytes + 5);
      expect(captured.isEmptyAudio, isFalse);
      expect(captured.knownPcm16Bytes, isNull);

      final expected48k = _scriptedDecoded48k(4);
      final expected = AsrDownsampler48to16().process(expected48k);
      expect(expected.length, 2560);

      final count = await captured.pcm16Bytes();
      expect(count, expected.length);
      final decodersAfterCount = decoders.length;
      expect(await captured.pcm16Bytes(), expected.length);
      expect(
        decoders.length,
        decodersAfterCount,
        reason: 'memoized Opus count decodes once',
      );

      final first = await captured.open();
      expect(
        decoders.length,
        decodersAfterCount + 1,
        reason: 'fresh open uses a fresh decoder',
      );
      expect(first.inputBytes, 3 * opusFrameBytes + 5);
      final drainedFirst = await _drainSource(first);
      expect(_bytesEqual(drainedFirst, expected), isTrue);
      expect(first.consumedBytes, 3 * opusFrameBytes + 5);
      expect(first.fraction, closeTo(1.0, 1e-9));
      await first.close();
      expect(decoders.last.frameLengths, <int>[160, 160, 160, 5]);
      expect(decoders.last.calls, 4);

      final second = await captured.open();
      final drainedSecond = await _drainSource(second);
      await second.close();
      expect(_bytesEqual(drainedSecond, expected), isTrue);
    });

    test('zero-frame Opus fails with the Opus decode error', () async {
      final path = p.join(tempDir.path, 'take_zero.opus');
      File(path).writeAsBytesSync(opusPayload(2), flush: true);
      var runCalls = 0;
      await expectLater(
        LocalTranscriptionService(
          decoderFactory: () => _ScriptedDecoder(returnNull: true),
        ).transcribeBounded(
          path: path,
          run: (file, callbacks) async {
            runCalls++;
            await file.pcm16Bytes();
            return '';
          },
        ),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            _zh.asrLocalOpusDecodeFailed,
          ),
        ),
      );
      expect(runCalls, lessThanOrEqualTo(1));
    });

    test('.opus.bin is refused before any file access', () async {
      for (final name in const <String>['missing.opus.bin', 'missing.OPUS.BIN']) {
        final path = p.join(tempDir.path, name);
        await expectLater(
          LocalPcm16File.open(path),
          throwsA(
            isA<LocalTranscriptionFailure>().having(
              (error) => error.message,
              'message',
              _zh.libraryEncryptedCannotTranscribe,
            ),
          ),
        );
        var runCalls = 0;
        await expectLater(
          const LocalTranscriptionService().transcribeBounded(
            path: path,
            run: (file, callbacks) async {
              runCalls++;
              return '';
            },
          ),
          throwsA(
            isA<LocalTranscriptionFailure>().having(
              (error) => error.message,
              'message',
              _zh.libraryEncryptedCannotTranscribe,
            ),
          ),
        );
        expect(runCalls, 0);
      }
    });

    test('OggS .opus is rejected as raw Opus required', () async {
      final path = p.join(tempDir.path, 'ogg_opus.opus');
      final bytes = Uint8List(12)
        ..setRange(0, 4, 'OggS'.codeUnits)
        ..[4] = 0
        ..[5] = 2;
      _writeRaw(path, bytes);
      await expectLater(
        LocalPcm16File.open(path),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            _zh.asrLocalRawOpusRequired,
          ),
        ),
      );
    });

    test('.ogg falls back to the sibling .opus and reports a missing sibling', () async {
      final oggPath = p.join(tempDir.path, 'take_ogg.ogg');
      final opusPath = p.join(tempDir.path, 'take_ogg.opus');
      _writeRaw(oggPath, Uint8List(64));
      final opusBytes = opusPayload(2);
      File(opusPath).writeAsBytesSync(opusBytes, flush: true);
      final decoders = <_ScriptedDecoder>[];
      _ScriptedDecoder makeDecoder() {
        final decoder = _ScriptedDecoder();
        decoders.add(decoder);
        return decoder;
      }

      var drainedLength = -1;
      var sampleRate = -1;
      final text = await LocalTranscriptionService(
        decoderFactory: makeDecoder,
      ).transcribeBounded(
        path: oggPath,
        run: (file, callbacks) async {
          sampleRate = file.sampleRate;
          expect(file.inputBytes, opusBytes.length);
          final source = await file.open();
          final drained = await _drainSource(source);
          drainedLength = drained.length;
          await source.close();
          return 'ogg-ok';
        },
      );
      expect(text, 'ogg-ok');
      expect(sampleRate, 48000);
      expect(drainedLength, 1280, reason: '2 frames x 1920 B 48k -> 1280 B 16k');
      expect(decoders.last.calls, 2);

      final lonelyOgg = p.join(tempDir.path, 'lonely.ogg');
      _writeRaw(lonelyOgg, Uint8List(64));
      await expectLater(
        LocalPcm16File.open(lonelyOgg),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            _zh.asrLocalMissingOpus,
          ),
        ),
      );
    });
  });

  group('WavPcm16Header.formatSupported', () {
    test('bridges supported and unsupported headers without changing parse', () {
      final valid16k = _wavHeader(16000, 3200);
      final valid48k = _wavHeader(48000, 9600);
      final empty16k = _wavHeader(16000, 0);
      expect(WavPcm16Header.formatSupported(valid16k), isTrue);
      expect(WavPcm16Header.formatSupported(valid48k), isTrue);
      expect(WavPcm16Header.formatSupported(empty16k), isTrue);
      expect(WavPcm16Header.parse(empty16k, 44), isNull);
      final parsed = WavPcm16Header.parse(valid16k, 44 + 3200);
      expect(parsed, isNotNull);
      expect(parsed!.sampleRate, 16000);
      expect(parsed.dataLength, 3200);

      Uint8List mutate(void Function(ByteData view) apply) {
        final copy = Uint8List.fromList(valid16k);
        apply(ByteData.sublistView(copy));
        return copy;
      }

      final unsupported = <({String name, Uint8List header})>[
        (
          name: 'float format',
          header: mutate((view) => view.setUint16(20, 3, Endian.little)),
        ),
        (
          name: 'stereo',
          header: mutate((view) => view.setUint16(22, 2, Endian.little)),
        ),
        (
          name: '8-bit',
          header: mutate((view) => view.setUint16(34, 8, Endian.little)),
        ),
        (
          name: '44.1 kHz',
          header: mutate((view) => view.setUint32(24, 44100, Endian.little)),
        ),
        (
          name: 'non-data tag',
          header: mutate((view) {
            for (var i = 0; i < 4; i++) {
              view.setUint8(36 + i, 'DATA'.codeUnitAt(i));
            }
          }),
        ),
        (name: 'short header', header: Uint8List.sublistView(valid16k, 0, 20)),
      ];
      for (final item in unsupported) {
        expect(
          WavPcm16Header.formatSupported(item.header),
          isFalse,
          reason: item.name,
        );
        expect(
          WavPcm16Header.parse(
            item.header,
            item.header.length < 44 ? item.header.length : 44 + 3200,
          ),
          isNull,
          reason: 'parse stays null for ${item.name}',
        );
      }
    });

    test('malformed and unsupported WAV errors are unchanged', () async {
      Future<void> expectOpenFailure(String name, List<int> bytes, String message) async {
        final path = p.join(tempDir.path, name);
        _writeRaw(path, bytes);
        await expectLater(
          LocalPcm16File.open(path),
          throwsA(
            isA<LocalTranscriptionFailure>().having(
              (error) => error.message,
              'message',
              message,
            ),
          ),
          reason: name,
        );
      }

      final notWav = Uint8List.fromList('not a wav!!!'.codeUnits);
      await expectOpenFailure('not_wav.wav', notWav, _zh.asrLocalNotWav);
      await expectOpenFailure(
        'short_riff.wav',
        Uint8List.fromList(<int>[
          ...'RIFF'.codeUnits,
          0,
          0,
          0,
          0,
          ...'WAVE'.codeUnits,
          0,
          0,
          0,
          0,
          0,
          0,
          0,
          0,
        ]),
        _zh.asrLocalNotWav,
      );
      await expectOpenFailure('empty_file.wav', const <int>[], _zh.asrLocalNotWav);

      Uint8List mutate(void Function(ByteData view) apply) {
        final copy = Uint8List.fromList(_wavHeader(16000, 3200));
        apply(ByteData.sublistView(copy));
        return Uint8List.fromList(<int>[...copy, ...List<int>.filled(3200, 0)]);
      }

      await expectOpenFailure(
        'float.wav',
        mutate((view) => view.setUint16(20, 3, Endian.little)),
        _zh.asrLocalUnsupportedWav,
      );
      await expectOpenFailure(
        'stereo.wav',
        mutate((view) => view.setUint16(22, 2, Endian.little)),
        _zh.asrLocalUnsupportedWav,
      );
      await expectOpenFailure(
        'eight_bit.wav',
        mutate((view) => view.setUint16(34, 8, Endian.little)),
        _zh.asrLocalUnsupportedWav,
      );
      await expectOpenFailure(
        'rate.wav',
        mutate((view) => view.setUint32(24, 44100, Endian.little)),
        _zh.asrLocalUnsupportedWav,
      );
      await expectOpenFailure(
        'bad_tag.wav',
        mutate((view) {
          for (var i = 0; i < 4; i++) {
            view.setUint8(36 + i, 'DATA'.codeUnitAt(i));
          }
        }),
        _zh.asrLocalUnsupportedWav,
      );
    });
  });

  group('verifyUnchanged', () {
    test('detects size and mtime changes at file and source level', () async {
      final path = p.join(tempDir.path, 'verify_size.wav');
      await _writeWavIncremental(
        path,
        sampleRate: 16000,
        dataBytes: 64000,
        byteAt: (i) => _byteAt(i, 33),
      );
      final file = await LocalPcm16File.open(path);
      await file.verifyUnchanged();
      final source = await file.open();
      final List<int>? first = await source.read(maxBytes: 4096);
      expect(first, isNotNull);
      File(path).writeAsBytesSync(<int>[1, 2, 3], mode: FileMode.append, flush: true);
      await expectLater(
        file.verifyUnchanged(),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            _zh.asrLocalFileChanged,
          ),
        ),
      );
      await expectLater(
        source.verifyUnchanged(),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            _zh.asrLocalFileChanged,
          ),
        ),
      );
      await source.close();

      final mtimePath = p.join(tempDir.path, 'verify_mtime.wav');
      await _writeWavIncremental(
        mtimePath,
        sampleRate: 16000,
        dataBytes: 32000,
        byteAt: (i) => _byteAt(i, 34),
      );
      final mtimeFile = await LocalPcm16File.open(mtimePath);
      await mtimeFile.verifyUnchanged();
      File(mtimePath).setLastModifiedSync(DateTime(2035, 1, 2, 3, 4, 5));
      await expectLater(
        mtimeFile.verifyUnchanged(),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            _zh.asrLocalFileChanged,
          ),
        ),
      );
    });

    test('transcribeBounded fails when the source changes during run', () async {
      final path = p.join(tempDir.path, 'verify_run.wav');
      await _writeWavIncremental(
        path,
        sampleRate: 16000,
        dataBytes: 32000,
        byteAt: (i) => _byteAt(i, 35),
      );
      await expectLater(
        const LocalTranscriptionService().transcribeBounded(
          path: path,
          run: (file, callbacks) async {
            await file.verifyUnchanged();
            File(path).writeAsBytesSync(
              <int>[9, 9, 9, 9],
              mode: FileMode.append,
              flush: true,
            );
            return 'changed';
          },
        ),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            _zh.asrLocalFileChanged,
          ),
        ),
      );
    });
  });

  group('Pcm16FixedChunker', () {
    test('chunks match the legacy sublistView loop for exact multiples, tails and varied sizes', () async {
      final lengths = <int>[32000, 64000, 100000, 1, 131072, 40001];
      final chunkSizes = <int>[32000, 65536, 1000, 50000, 2];
      for (final chunkBytes in chunkSizes) {
        for (final length in lengths) {
          final pcm = Uint8List(length);
          for (var i = 0; i < length; i++) {
            pcm[i] = _byteAt(i, 41 + chunkBytes);
          }
          final path = p.join(tempDir.path, 'chunk_${chunkBytes}_$length.wav');
          _writeWavFromPcm(path, pcm, sampleRate: 16000);
          final file = await LocalPcm16File.open(path);
          final source = await file.open();
          final actual = await _drainChunker(source, chunkBytes);
          await source.close();
          _expectChunksEqual(
            actual,
            _legacyChunks(pcm, chunkBytes),
            'chunkBytes=$chunkBytes length=$length',
          );
        }
      }
    });

    test('chunker over a 48k WAV matches the legacy loop over downsampled bytes', () async {
      const dataBytes = 144000;
      final path = p.join(tempDir.path, 'chunk_48k.wav');
      await _writeWavIncremental(
        path,
        sampleRate: 48000,
        dataBytes: dataBytes,
        byteAt: (i) => _byteAt(i, 42),
      );
      final expected = _expected16k(48000, dataBytes, (i) => _byteAt(i, 42));
      final file = await LocalPcm16File.open(path);
      final source = await file.open();
      final actual = await _drainChunker(source, 32000);
      await source.close();
      _expectChunksEqual(actual, _legacyChunks(expected, 32000), '48k chunker');
    });
  });

  group('Pcm16BoundedSegmenter', () {
    test('byte-parity with the IAT splitter on silence, speech, exact multiples and tails', () async {
      const maxSeconds = 5;
      const maxBytes = maxSeconds * 32000;
      final layouts = <({String name, Uint8List pcm})>[
        (
          name: 'silence near limit with tail',
          pcm: _layoutPcm(
            totalBytes: 240000,
            silentFrames: <int>[for (var f = 100; f <= 119; f++) f],
          ),
        ),
        (
          name: 'all speech hard cut with tail',
          pcm: _layoutPcm(totalBytes: 240000, silentFrames: const <int>[]),
        ),
        (
          name: 'exact multiple single segment',
          pcm: _layoutPcm(totalBytes: maxBytes, silentFrames: const <int>[]),
        ),
        (
          name: 'exact double multiple',
          pcm: _layoutPcm(
            totalBytes: maxBytes * 2,
            silentFrames: <int>[for (var f = 100; f <= 110; f++) f],
          ),
        ),
        (
          name: 'non frame aligned tail',
          pcm: _layoutPcm(
            totalBytes: 240000 + 1000,
            silentFrames: <int>[for (var f = 120; f <= 130; f++) f],
          ),
        ),
      ];
      for (final layout in layouts) {
        final path = p.join(tempDir.path, 'seg_iat_${layout.name.replaceAll(' ', '_')}.wav');
        _writeWavFromPcm(path, layout.pcm, sampleRate: 16000);
        final file = await LocalPcm16File.open(path);
        final source = await file.open();
        final actual = await _drainSegmenter(
          source,
          maxSeconds: maxSeconds,
          lookbackSeconds: 3,
          frameBytes: 1280,
          silenceThresholdRms: 350,
        );
        await source.close();
        final expected = splitPcm16kForIat(layout.pcm, maxSeconds: maxSeconds);
        expect(
          actual.length,
          expected.length,
          reason: '${layout.name}: segment count',
        );
        for (var i = 0; i < expected.length; i++) {
          expect(
            _bytesEqual(actual[i], expected[i]),
            isTrue,
            reason: '${layout.name}: segment $i length/bytes',
          );
        }
      }
    });

    test('byte-parity with the IAT splitter at the default 55 s limit', () async {
      const frameBytes = 1280;
      // 60 s: silence in the 3 s lookback window, then a 5 s tail.
      final pcm = _layoutPcm(
        totalBytes: 60 * 32000,
        silentFrames: <int>[for (var f = 1330; f <= 1350; f++) f],
        frameBytes: frameBytes,
      );
      final path = p.join(tempDir.path, 'seg_iat_default.wav');
      _writeWavFromPcm(path, pcm, sampleRate: 16000);
      final file = await LocalPcm16File.open(path);
      final source = await file.open();
      final actual = await _drainSegmenter(
        source,
        maxSeconds: 55,
        lookbackSeconds: 3,
        frameBytes: frameBytes,
        silenceThresholdRms: 350,
      );
      await source.close();
      final expected = splitPcm16kForIat(pcm);
      expect(actual.length, expected.length);
      for (var i = 0; i < expected.length; i++) {
        expect(_bytesEqual(actual[i], expected[i]), isTrue, reason: 'segment $i');
      }
    });

    test('byte-parity with the Doubao fast-push splitter on silence, speech, exact multiples and tails', () async {
      const frameBytes = 1280;
      final layouts = <({String name, Uint8List pcm, int maxSeconds})>[
        (
          name: 'silence near limit with tail',
          maxSeconds: 8,
          pcm: _layoutPcm(
            totalBytes: 10 * 32000,
            silentFrames: <int>[for (var f = 170; f <= 180; f++) f],
            frameBytes: frameBytes,
          ),
        ),
        (
          name: 'all speech hard cut with tail',
          maxSeconds: 8,
          pcm: _layoutPcm(
            totalBytes: 10 * 32000,
            silentFrames: const <int>[],
            frameBytes: frameBytes,
          ),
        ),
        (
          name: 'exact multiple single segment',
          maxSeconds: 8,
          pcm: _layoutPcm(
            totalBytes: 8 * 32000,
            silentFrames: const <int>[],
            frameBytes: frameBytes,
          ),
        ),
        (
          name: 'exact double multiple',
          maxSeconds: 8,
          pcm: _layoutPcm(
            totalBytes: 16 * 32000,
            silentFrames: <int>[for (var f = 170; f <= 180; f++) f],
            frameBytes: frameBytes,
          ),
        ),
        (
          name: 'non frame aligned tail',
          maxSeconds: 8,
          pcm: _layoutPcm(
            totalBytes: 10 * 32000 + 1000,
            silentFrames: <int>[for (var f = 170; f <= 180; f++) f],
            frameBytes: frameBytes,
          ),
        ),
      ];
      for (final layout in layouts) {
        final path = p.join(
          tempDir.path,
          'seg_doubao_${layout.name.replaceAll(' ', '_')}.wav',
        );
        _writeWavFromPcm(path, layout.pcm, sampleRate: 16000);
        final file = await LocalPcm16File.open(path);
        final source = await file.open();
        final actual = await _drainSegmenter(
          source,
          maxSeconds: layout.maxSeconds,
          lookbackSeconds: 5,
          frameBytes: frameBytes,
          silenceThresholdRms: 350,
        );
        await source.close();
        final expected = AsrDoubaoAdapter.splitFastPushPcm16k(
          layout.pcm,
          maxSeconds: layout.maxSeconds,
        );
        expect(actual.length, expected.length, reason: '${layout.name}: count');
        for (var i = 0; i < expected.length; i++) {
          expect(
            _bytesEqual(actual[i], expected[i]),
            isTrue,
            reason: '${layout.name}: segment $i bytes',
          );
        }
      }
    });

    test('byte-parity with the Doubao splitter at the default 600 s limit', () async {
      final frames = 601 * 1000 ~/ 40; // 15025 frames of 40 ms = 601 s
      final totalBytes = frames * 1280;
      final silent = <int>[
        for (var f = 14900; f <= 14920; f++) f,
      ];
      final pcm = _layoutPcm(
        totalBytes: totalBytes,
        silentFrames: silent,
        frameBytes: 1280,
      );
      final path = p.join(tempDir.path, 'seg_doubao_default.wav');
      _writeWavFromPcm(path, pcm, sampleRate: 16000);
      final file = await LocalPcm16File.open(path);
      final source = await file.open();
      final actual = await _drainSegmenter(
        source,
        maxSeconds: 600,
        lookbackSeconds: 5,
        frameBytes: 1280,
        silenceThresholdRms: 350,
      );
      await source.close();
      final expected = AsrDoubaoAdapter.splitFastPushPcm16k(pcm);
      expect(actual.length, expected.length);
      for (var i = 0; i < expected.length; i++) {
        expect(_bytesEqual(actual[i], expected[i]), isTrue, reason: 'segment $i');
      }
      // All-zero 601 s still splits into two segments.
      final zeros = Uint8List(frames * 1280);
      final zerosPath = p.join(tempDir.path, 'seg_doubao_zeros.wav');
      _writeWavFromPcm(zerosPath, zeros, sampleRate: 16000);
      final zerosFile = await LocalPcm16File.open(zerosPath);
      final zerosSource = await zerosFile.open();
      final zerosActual = await _drainSegmenter(
        zerosSource,
        maxSeconds: 600,
        lookbackSeconds: 5,
        frameBytes: 1280,
        silenceThresholdRms: 350,
      );
      await zerosSource.close();
      final zerosExpected = AsrDoubaoAdapter.splitFastPushPcm16k(zeros);
      expect(zerosActual.length, zerosExpected.length);
      for (var i = 0; i < zerosExpected.length; i++) {
        expect(_bytesEqual(zerosActual[i], zerosExpected[i]), isTrue, reason: 'zero segment $i');
      }
    });
  });

  group('buildWavMultipartBounded', () {
    test('small in-memory chunk matches the synchronous multipart bytes exactly', () async {
      const fields = <String, String>{
        'response_format': 'json',
        'language': 'zh',
        'timestamps': '1',
      };
      final pcm = Uint8List(32000);
      for (var i = 0; i < pcm.length; i++) {
        pcm[i] = _byteAt(i, 51);
      }
      const boundary = '----anker-asr-fixed-small';
      final payload = await buildWavMultipartBounded(
        pcm,
        fields,
        boundary: boundary,
      );
      final expected = buildAsrMultipart(
        wavBytes: buildWav16k(pcm),
        fields: fields,
        boundary: boundary,
      );
      expect(payload.boundary, boundary);
      expect(payload.contentType, expected.contentType);
      expect(payload.bodyBytes.length, expected.bodyBytes.length);
      expect(_bytesEqual(payload.bodyBytes, expected.bodyBytes), isTrue);
      final parsed = _parseMultipartBody(payload.bodyBytes, boundary);
      expect(parsed.fields, fields);
      expect(_bytesEqual(parsed.file, buildWav16k(pcm)), isTrue);
    });

    test('large chunk uses the isolate path and matches sync output for the same boundary', () async {
      expect(mainThreadPackagingBudgetBytes, 512 * 1024);
      const fields = <String, String>{
        'response_format': 'json',
        'language': 'zh',
        'context': 'line1\r\nline2',
        'timestamps': '1',
      };
      // 17 s of 16 kHz PCM16 = 544000 B, above the 512 KiB main-thread budget.
      final pcm = Uint8List(17 * 32000);
      for (var i = 0; i < pcm.length; i++) {
        pcm[i] = _byteAt(i, 52);
      }
      expect(pcm.length, greaterThan(mainThreadPackagingBudgetBytes));
      const boundary = '----anker-asr-fixed-large';
      final payload = await buildWavMultipartBounded(
        pcm,
        fields,
        boundary: boundary,
      );
      final expected = buildAsrMultipart(
        wavBytes: buildWav16k(pcm),
        fields: fields,
        boundary: boundary,
      );
      expect(payload.boundary, boundary);
      expect(payload.contentType, expected.contentType);
      expect(payload.bodyBytes.length, expected.bodyBytes.length);
      expect(_bytesEqual(payload.bodyBytes, expected.bodyBytes), isTrue);
      final parsed = _parseMultipartBody(payload.bodyBytes, boundary);
      expect(parsed.fields['context'], 'line1  line2');
      expect(_bytesEqual(parsed.file, buildWav16k(pcm)), isTrue);
    });

    test('budgetBytes selects the synchronous and isolate paths with identical results', () async {
      final pcm = Uint8List(32000);
      for (var i = 0; i < pcm.length; i++) {
        pcm[i] = _byteAt(i, 53);
      }
      const fields = <String, String>{'response_format': 'json', 'timestamps': '1'};
      const boundary = '----anker-asr-budget';
      final small = await buildWavMultipartBounded(
        pcm,
        fields,
        boundary: boundary,
        budgetBytes: pcm.length,
      );
      final isolatePath = await buildWavMultipartBounded(
        pcm,
        fields,
        boundary: boundary,
        budgetBytes: 1024,
      );
      final expected = buildAsrMultipart(
        wavBytes: buildWav16k(pcm),
        fields: fields,
        boundary: boundary,
      );
      expect(_bytesEqual(small.bodyBytes, expected.bodyBytes), isTrue);
      expect(_bytesEqual(isolatePath.bodyBytes, expected.bodyBytes), isTrue);
      expect(isolatePath.contentType, expected.contentType);
    });

    test('default boundary is self-describing and matches the sync builder for that boundary', () async {
      final pcm = Uint8List(1024);
      for (var i = 0; i < pcm.length; i++) {
        pcm[i] = _byteAt(i, 54);
      }
      const fields = <String, String>{'response_format': 'json'};
      final payload = await buildWavMultipartBounded(pcm, fields);
      expect(payload.contentType, 'multipart/form-data; boundary=${payload.boundary}');
      final expected = buildAsrMultipart(
        wavBytes: buildWav16k(pcm),
        fields: fields,
        boundary: payload.boundary,
      );
      expect(_bytesEqual(payload.bodyBytes, expected.bodyBytes), isTrue);
    });
  });
}
