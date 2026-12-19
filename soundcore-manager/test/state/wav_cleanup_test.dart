// Fail-closed rules for deleting a derived `.wav` while keeping its raw
// `.opus`.
//
// Everything here is pure filesystem shape: one listing of the exports
// directory plus the 44-byte WAV header / Opus head-tail probes. The
// controller-owned live conditions (recording, paused, playing, transfer) are
// injected as predicates so they can be asserted without a device.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('wav_cleanup_rules_');
  });

  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<List<WavCleanupEntry>> listEntries() => WavCleanup.entries(dir);

  Future<WavCleanupPlan> evaluate({
    Map<int, String>? catalogPaths,
    String? blockedReason,
    bool Function(int fileId, String wavPath, String opusPath)? isLocked,
    bool Function(int fileId, String path)? isPlaying,
  }) async {
    final entries = await listEntries();
    final catalog =
        catalogPaths ??
        <int, String>{
          for (final entry in entries)
            if (entry.isWav && entry.fileId != null) entry.fileId!: entry.path,
        };
    return WavCleanup.evaluate(
      entries: entries,
      catalogPaths: catalog,
      blockedReason: blockedReason,
      isLocked: isLocked ?? (_, _, _) => false,
      isPlaying: isPlaying ?? (_, _) => false,
      now: DateTime(2026, 3, 1, 12),
    );
  }

  WavCleanupSkip skipAt(WavCleanupPlan plan, String path) =>
      plan.skips.singleWhere((skip) => skip.path == path);

  /// Writes an Opus sibling older than [writeWavOnly]'s default mtime, so the
  /// specific gate under test (size/header/alignment) is what trips first.
  File writeOpus(String name, List<int> bytes) {
    final file = File(p.join(dir.path, name))
      ..writeAsBytesSync(bytes, flush: true);
    file.setLastModifiedSync(DateTime(2026, 1, 1, 11));
    return file;
  }

  group('entries', () {
    test(
      'lists only first-level files with a supported catalogue name',
      () async {
        final wav = File(p.join(dir.path, '1783917051.wav'))
          ..writeAsBytesSync(wavForOpus(opusFrameBytes));
        final opus = File(p.join(dir.path, '1783917051_会议.opus'))
          ..writeAsBytesSync(opusPayload(1));
        final raw = File(p.join(dir.path, '1783917052.opus.bin'))
          ..writeAsBytesSync(opusPayload(1));
        // A partial Opus slice and an interrupted WAV conversion are not
        // catalogue names, but they are inventoried so the storage statistics
        // can explain the directory (never as cleanup candidates).
        final incomplete = File(p.join(dir.path, '1783917055.opus.incomplete'))
          ..writeAsBytesSync(const [1, 2, 3]);
        final partialWav = File(p.join(dir.path, '1783917053.wav.part'))
          ..writeAsBytesSync(const [1, 2, 3]);

        // Not catalogue names: an unsupported extension, a playable sidecar
        // and a non-numeric stem.
        for (final name in const ['1783917054.ogg', 'meeting.wav']) {
          File(p.join(dir.path, name)).writeAsBytesSync(const [1, 2, 3]);
        }
        // A directory named like a WAV is not a file and must be skipped.
        Directory(p.join(dir.path, '1783917056.wav')).createSync();

        final entries = await listEntries();
        expect(entries.map((entry) => entry.name).toList(), [
          '1783917051.wav',
          '1783917051_会议.opus',
          '1783917052.opus.bin',
          '1783917053.wav.part',
          '1783917055.opus.incomplete',
        ]);
        expect(entries[0].kind, WavCleanupEntryKind.wav);
        expect(entries[0].fileId, 1783917051);
        expect(entries[0].bytes, wav.lengthSync());
        expect(entries[0].modified, wav.lastModifiedSync());
        expect(entries[1].kind, WavCleanupEntryKind.opus);
        expect(entries[1].fileId, 1783917051);
        expect(entries[2].kind, WavCleanupEntryKind.rawOpus);
        expect(entries[2].fileId, 1783917052);
        expect(entries[3].kind, WavCleanupEntryKind.partialWav);
        expect(entries[3].fileId, 1783917053);
        expect(entries[3].bytes, partialWav.lengthSync());
        expect(entries[3].isWav, isFalse);
        expect(entries[3].isOpus, isFalse);
        expect(entries[4].kind, WavCleanupEntryKind.incompleteOpus);
        expect(entries[4].fileId, 1783917055);
        expect(entries[4].bytes, incomplete.lengthSync());
        expect(entries[4].isOpus, isFalse);
        expect(entries[4].isWav, isFalse);
        expect(opus.lengthSync(), opusFrameBytes);
        expect(raw.lengthSync(), opusFrameBytes);
      },
    );

    test('a missing exports directory is an empty inventory', () async {
      expect(
        await WavCleanup.entries(Directory(p.join(dir.path, 'gone'))),
        isEmpty,
      );
    });
  });

  group('partial leftovers', () {
    /// Writes [name] and pins its mtime so the age rule is deterministic.
    File writePartial(String name, DateTime modified, {int bytes = 7}) {
      final file = File(p.join(dir.path, name))
        ..writeAsBytesSync(List<int>.filled(bytes, 1), flush: true);
      file.setLastModifiedSync(modified);
      return file;
    }

    test('only `.wav.part` and `.opus.part` may ever be deleted', () async {
      final now = DateTime(2026, 3, 1, 12);
      final old = now.subtract(const Duration(hours: 2));
      final wavPart = writePartial('2101.wav.part', old);
      final opusPart = writePartial('2102.opus.part', old);
      final incomplete = writePartial('2103.opus.incomplete', old);
      final raw = writePartial('2104.opus.bin', old);
      final wav = writePartial('2105.wav', old);
      final opus = writePartial('2106.opus', old);
      final ogg = writePartial('2107.ogg', old);

      final entries = await listEntries();
      final stale = WavCleanup.stalePartialEntries(entries, now: now);

      expect(stale.map((entry) => entry.path).toList()..sort(), [
        wavPart.path,
        opusPart.path,
      ]);
      for (final finalFile in [incomplete, raw, wav, opus]) {
        expect(
          WavCleanup.isDeletablePartial(
            entries.singleWhere((entry) => entry.path == finalFile.path),
          ),
          isFalse,
          reason: p.basename(finalFile.path),
        );
        expect(
          stale.any((entry) => entry.path == finalFile.path),
          isFalse,
          reason: '${p.basename(finalFile.path)} is never a cleanup target',
        );
      }
      // A playable sidecar is not even WAV/Opus inventory.
      expect(
        entries.any((entry) => entry.path == ogg.path),
        isFalse,
        reason: '2107.ogg is not part of the cleanup inventory',
      );
      expect(stale.any((entry) => entry.path == ogg.path), isFalse);
    });

    test(
      'a numeric prefix inside a longer stem is not an app-written partial',
      () async {
        // `fileIdFromPath` only reads the leading digit run, so `123abc...`
        // would resolve to id 123. The app never writes that name; only the
        // exact `<id>[_<label>].<wav|opus>.part` shapes may be deleted.
        final now = DateTime(2026, 3, 1, 12);
        final old = now.subtract(const Duration(hours: 2));
        final canonicalWav = writePartial('123.wav.part', old);
        final labeledOpus = writePartial('123_周会.opus.part', old);
        writePartial('123abc.wav.part', old);
        writePartial('123abc.opus.part', old);

        final entries = await listEntries();
        final byName = {for (final entry in entries) entry.name: entry};
        // Both names are inventoried (with the numeric prefix as their id),
        // but neither may become a cleanup target.
        expect(byName['123abc.wav.part']!.fileId, 123);
        expect(byName['123abc.opus.part']!.fileId, 123);
        for (final name in const ['123abc.wav.part', '123abc.opus.part']) {
          expect(
            WavCleanup.isDeletablePartial(byName[name]!),
            isFalse,
            reason: '$name is not a name the app writes',
          );
        }

        final stale = WavCleanup.stalePartialEntries(entries, now: now);
        expect(
          stale.map((entry) => entry.path).toSet(),
          {canonicalWav.path, labeledOpus.path},
          reason:
              'only the canonical and labelled app-written partials '
              'remain eligible',
        );
      },
    );

    test(
      'a partial must be idle for ten minutes and not owned by an id',
      () async {
        final now = DateTime(2026, 3, 1, 12);
        final fresh = writePartial(
          '2111.wav.part',
          now.subtract(const Duration(minutes: 9, seconds: 59)),
        );
        final boundary = writePartial(
          '2112.wav.part',
          now.subtract(WavCleanup.stalePartialMinimumAge),
        );
        writePartial(
          '2113.opus.part',
          now.subtract(const Duration(minutes: 11)),
        );
        final busyOld = writePartial(
          '2114.opus.part',
          now.subtract(const Duration(minutes: 11)),
        );

        final entries = await listEntries();
        final stale = WavCleanup.stalePartialEntries(
          entries,
          now: now,
          isBusy: (entry) => entry.fileId == 2114,
        );

        expect(stale.map((entry) => p.basename(entry.path)).toList()..sort(), [
          '2112.wav.part',
          '2113.opus.part',
        ]);
        expect(
          stale.any((entry) => entry.path == fresh.path),
          isFalse,
          reason: 'a live writer may still be appending to a nine-minute part',
        );
        expect(
          stale.any((entry) => entry.path == busyOld.path),
          isFalse,
          reason: 'a conversion/pull for the id owns its partial',
        );
        // Exactly at the cutoff is stale: the writer has been idle the whole
        // minimum window, and the controller re-checks the stat immediately
        // before the unlink anyway.
        expect(stale.any((entry) => entry.path == boundary.path), isTrue);
      },
    );

    test('a partial without a leading file id is never deletable', () async {
      final now = DateTime(2026, 3, 1, 12);
      final old = now.subtract(const Duration(hours: 2));
      writePartial('meeting.wav.part', old);
      writePartial('notes.opus.part', old);
      // A numeric stem with a label still parses the leading id.
      final numbered = writePartial('2109_会议.wav.part', old);

      final entries = await listEntries();
      final byName = {for (final entry in entries) entry.name: entry};
      expect(byName['meeting.wav.part']!.fileId, isNull);
      expect(byName['notes.opus.part']!.fileId, isNull);
      expect(
        WavCleanup.isDeletablePartial(byName['meeting.wav.part']!),
        isFalse,
        reason: 'the app never writes a .part without its numeric file id',
      );
      expect(
        WavCleanup.isDeletablePartial(byName['notes.opus.part']!),
        isFalse,
      );
      final stale = WavCleanup.stalePartialEntries(entries, now: now);
      expect(stale.map((entry) => entry.path), [numbered.path]);
    });
  });

  group('evaluate', () {
    test('a proven pair becomes a candidate and counts its bytes', () async {
      final pair = writeWavPair(dir, 2001, frames: 2, label: '会议');
      final wavBytes = File(pair.wavPath).lengthSync();

      final plan = await evaluate();

      expect(plan.blockedReason, isNull);
      expect(plan.wavCount, 1);
      expect(plan.wavBytes, wavBytes);
      expect(plan.reclaimableCount, 1);
      expect(plan.reclaimableBytes, wavBytes);
      final candidate = plan.candidates.single;
      expect(candidate.fileId, 2001);
      expect(candidate.wavPath, pair.wavPath);
      expect(candidate.opusPath, pair.opusPath);
      expect(candidate.label, '会议');
      expect(candidate.wavBytes, wavBytes);
      expect(candidate.proof.opusBytes, 2 * opusFrameBytes);
      expect(candidate.proof.fingerprint.head, hasLength(64));
      expect(candidate.proof.fingerprint.tail, hasLength(64));
      expect(plan.skips, isEmpty);
    });

    test('a canonical `<id>.wav` carries an empty label', () async {
      writeWavPair(dir, 2002);
      final plan = await evaluate();
      expect(plan.candidates.single.label, isEmpty);
    });

    test('a WAV with no Opus is listed but never reclaimable', () async {
      final wavPath = writeWavOnly(dir, 2003);
      final plan = await evaluate();

      expect(plan.candidates, isEmpty);
      expect(plan.wavCount, 1);
      expect(plan.wavBytes, File(wavPath).lengthSync());
      expect(plan.reclaimableCount, 0);
      expect(plan.reclaimableBytes, 0);
      expect(skipAt(plan, wavPath).reason, WavCleanupSkipReason.missingOpus);
    });

    test(
      'a `.opus.bin` sibling is not the raw Opus the WAV came from',
      () async {
        final wavPath = writeWavOnly(dir, 2004);
        File(p.join(dir.path, '2004.opus.bin'))
            .writeAsBytesSync(opusPayload(1));
        final plan = await evaluate();
        expect(skipAt(plan, wavPath).reason, WavCleanupSkipReason.missingOpus);
      },
    );

    test('empty, unaligned and Ogg Opus payloads are refused', () async {
      final emptyWav = writeWavOnly(dir, 2005);
      writeOpus('2005.opus', const []);

      final unalignedWav = writeWavOnly(dir, 2006);
      writeOpus('2006.opus', Uint8List(opusFrameBytes + 1));

      final oggWav = writeWavOnly(dir, 2007);
      final ogg = Uint8List(opusFrameBytes);
      ogg.setAll(0, 'OggS'.codeUnits);
      ogg[4] = 1;
      writeOpus('2007.opus', ogg);

      final plan = await evaluate();
      expect(skipAt(plan, emptyWav).reason, WavCleanupSkipReason.opusEmpty);
      expect(
        skipAt(plan, unalignedWav).reason,
        WavCleanupSkipReason.opusNotFrameAligned,
      );
      expect(skipAt(plan, oggWav).reason, WavCleanupSkipReason.opusIsOgg);
      expect(plan.candidates, isEmpty);
    });

    test('a WAV that does not match the Opus frame count is refused', () async {
      // One byte short of `44 + frames * 1920`.
      final wavPath = writeWavOnly(dir, 2008);
      final wav = File(wavPath);
      final bytes = wav.readAsBytesSync();
      wav.writeAsBytesSync(bytes.sublist(0, bytes.length - 1));
      writeOpus('2008.opus', opusPayload(1));

      final plan = await evaluate();
      expect(skipAt(plan, wavPath).reason, WavCleanupSkipReason.sizeMismatch);
    });

    test('a truncated WAV and a corrupt header are refused', () async {
      final tinyPath = p.join(dir.path, '2009.wav');
      File(tinyPath).writeAsBytesSync(Uint8List(12));
      writeOpus('2009.opus', opusPayload(1));

      final badPath = writeWavOnly(dir, 2010);
      final bad = File(badPath);
      final bytes = bad.readAsBytesSync();
      bytes[0] = 0x58; // 'X' instead of 'R'
      bad.writeAsBytesSync(bytes);
      writeOpus('2010.opus', opusPayload(1));

      final plan = await evaluate();
      expect(skipAt(plan, tinyPath).reason, WavCleanupSkipReason.wavTooSmall);
      expect(
        skipAt(plan, badPath).reason,
        WavCleanupSkipReason.wavHeaderMismatch,
      );
    });

    test('an Opus newer than its WAV is refused', () async {
      final pair = writeWavPair(
        dir,
        2011,
        opusModified: DateTime(2026, 1, 1, 12, 0, 2),
        wavModified: DateTime(2026, 1, 1, 12, 0, 1),
      );
      final plan = await evaluate();
      expect(
        skipAt(plan, pair.wavPath).reason,
        WavCleanupSkipReason.opusNewerThanWav,
      );
    });

    test('duplicate WAV or Opus for one id is refused as a group', () async {
      final pair = writeWavPair(dir, 2012);
      final alternateWav = writeWavOnly(dir, 2012, label: '副本');
      final duplicateWavPlan = await evaluate();
      expect(
        skipAt(duplicateWavPlan, pair.wavPath).reason,
        WavCleanupSkipReason.duplicateWav,
      );
      expect(
        skipAt(duplicateWavPlan, alternateWav).reason,
        WavCleanupSkipReason.duplicateWav,
      );
      expect(duplicateWavPlan.candidates, isEmpty);

      File(alternateWav).deleteSync();
      File(p.join(dir.path, '2012_另一份.opus')).writeAsBytesSync(opusPayload(1));
      final duplicateOpusPlan = await evaluate();
      expect(
        skipAt(duplicateOpusPlan, pair.wavPath).reason,
        WavCleanupSkipReason.duplicateOpus,
      );
    });

    test('a WAV that is not the catalogue path is refused', () async {
      final pair = writeWavPair(dir, 2013, label: '旧副本');
      final plan = await evaluate(
        catalogPaths: {2013: p.join(dir.path, '2013.opus')},
      );
      expect(
        skipAt(plan, pair.wavPath).reason,
        WavCleanupSkipReason.notCatalogPath,
      );
    });

    test(
      'controller-owned lock and playback predicates refuse candidates',
      () async {
        final pair = writeWavPair(dir, 2014);
        final locked = await evaluate(isLocked: (id, wav, opus) => id == 2014);
        expect(
          skipAt(locked, pair.wavPath).reason,
          WavCleanupSkipReason.recordingLocked,
        );

        final playingWav = await evaluate(
          isPlaying: (id, path) => path == pair.wavPath,
        );
        expect(
          skipAt(playingWav, pair.wavPath).reason,
          WavCleanupSkipReason.playing,
        );

        final playingOpus = await evaluate(
          isPlaying: (id, path) => path == pair.opusPath,
        );
        expect(
          skipAt(playingOpus, pair.wavPath).reason,
          WavCleanupSkipReason.playing,
        );
      },
    );

    test('an entry without a leading id is skipped as missingId', () async {
      final entry = WavCleanupEntry(
        path: p.join(dir.path, 'notes.wav'),
        name: 'notes.wav',
        fileId: null,
        kind: WavCleanupEntryKind.wav,
        bytes: 1964,
        modified: DateTime(2026, 1, 1),
      );
      final plan = await WavCleanup.evaluate(
        entries: [entry],
        catalogPaths: const {},
        blockedReason: null,
        isLocked: (_, _, _) => false,
        isPlaying: (_, _) => false,
        now: DateTime(2026, 3, 1, 12),
      );
      expect(plan.wavCount, 1);
      expect(plan.wavBytes, 1964);
      expect(plan.candidates, isEmpty);
      expect(plan.skips.single.reason, WavCleanupSkipReason.missingId);
    });

    test('a blocked scan still reports the WAV inventory', () async {
      final pair = writeWavPair(dir, 2015);
      final plan = await evaluate(blockedReason: '录音正在使用');
      expect(plan.blockedReason, '录音正在使用');
      expect(plan.candidates, isEmpty);
      expect(plan.wavCount, 1);
      expect(plan.wavBytes, File(pair.wavPath).lengthSync());
      expect(plan.skips.single.reason, WavCleanupSkipReason.blocked);
    });

    test('Opus-only ids produce neither candidates nor skips', () async {
      File(p.join(dir.path, '2016.opus')).writeAsBytesSync(opusPayload(1));
      final plan = await evaluate();
      expect(plan.wavCount, 0);
      expect(plan.wavBytes, 0);
      expect(plan.candidates, isEmpty);
      expect(plan.skips, isEmpty);
    });
  });

  // Cleanup statistics: `.opus.bin` stays visible for delete/diagnosis and is
  // counted separately, while `.ogg` sidecars are outside the cleanup
  // inventory (there is no "other occupancy" bucket for them yet). Neither may
  // change the existing WAV-pair decision.
  group('encrypted raw and playable sidecars', () {
    test('`.opus.bin` is ciphertext statistics, never a cleanup input',
        () async {
      final bin = File(p.join(dir.path, '2201.opus.bin'))
        ..writeAsBytesSync(opusPayload(3));
      final plan = await evaluate();

      expect(plan.rawOpusCount, 1);
      expect(plan.rawOpusBytes, bin.lengthSync());
      expect(plan.trackedBytes, 0);
      expect(plan.candidates, isEmpty);
      expect(plan.skips, isEmpty);
      expect(plan.reclaimableBytes, 0);
    });

    test('a ciphertext sibling does not disturb a proven WAV pair', () async {
      final pair = writeWavPair(dir, 2202);
      final bin = File(p.join(dir.path, '2202.opus.bin'))
        ..writeAsBytesSync(opusPayload(4));
      final plan = await evaluate();

      expect(plan.candidates.single.wavPath, pair.wavPath);
      expect(plan.candidates.single.opusPath, pair.opusPath);
      expect(plan.skips, isEmpty);
      expect(plan.rawOpusCount, 1);
      expect(plan.rawOpusBytes, bin.lengthSync());
      expect(
        plan.reclaimableBytes,
        File(pair.wavPath).lengthSync(),
        reason: 'ciphertext bytes are reported separately, never reclaimed',
      );
      expect(
        plan.trackedBytes,
        File(pair.wavPath).lengthSync() + File(pair.opusPath).lengthSync(),
      );
    });

    test('`.ogg` sidecars stay outside inventory, totals and candidates',
        () async {
      final pair = writeWavPair(dir, 2203);
      File(p.join(dir.path, '2203.ogg')).writeAsBytesSync(const [1, 2, 3, 4]);
      File(p.join(dir.path, '2203.opus.bin.ogg'))
          .writeAsBytesSync(const [5, 6, 7, 8]);

      final entries = await listEntries();
      expect(
        entries.any((entry) => entry.name.endsWith('.ogg')),
        isFalse,
        reason: 'no `.ogg` inventory/other-occupancy bucket exists yet',
      );
      final plan = await evaluate();
      expect(plan.candidates.single.fileId, 2203);
      expect(plan.skips, isEmpty);
      expect(plan.rawOpusCount, 0);
      expect(
        plan.trackedBytes,
        File(pair.wavPath).lengthSync() + File(pair.opusPath).lengthSync(),
        reason: 'sidecar bytes must not inflate the tracked total',
      );
    });

    test('the storage breakdown has no ciphertext or sidecar bucket', () {
      const breakdown = WavStorageBreakdown(
        count: 1,
        bytes: 100,
        opusCount: 1,
        opusBytes: 200,
        incompleteCount: 1,
        incompleteBytes: 30,
        partialWavCount: 1,
        partialWavBytes: 40,
      );
      expect(breakdown.trackedBytes, 370);
      // Deliberately no rawOpus/ogg fields: those bytes are reported by the
      // cleanup plan and never folded into the WAV storage total.
      expect(WavStorageBreakdown.empty.trackedBytes, 0);
    });
  });

  group('size and header proof', () {
    test('expectedWavBytes is 44 + frames * 1920', () {
      expect(WavCleanup.expectedWavBytes(opusFrameBytes), 1964);
      expect(WavCleanup.expectedWavBytes(2 * opusFrameBytes), 3884);
      expect(WavCleanup.expectedWavBytes(0), -1);
      expect(WavCleanup.expectedWavBytes(-160), -1);
      expect(WavCleanup.expectedWavBytes(161), -1);
    });

    test('matchesWavHeader accepts the exact OpusWave header', () {
      final header = wavForOpus(opusFrameBytes).sublist(0, wavHeaderBytes);
      expect(
        WavCleanup.matchesWavHeader(
          header: header,
          wavBytes: 1964,
          opusBytes: opusFrameBytes,
        ),
        isTrue,
      );
    });

    test('matchesWavHeader rejects every altered field and bad sizes', () {
      final base = wavForOpus(opusFrameBytes).sublist(0, wavHeaderBytes);

      Uint8List changed(void Function(ByteData data) mutate) {
        final copy = Uint8List.fromList(base);
        mutate(ByteData.sublistView(copy));
        return copy;
      }

      final variants = <String, Uint8List>{
        'RIFF': changed((d) => d.setUint8(0, 0x58)),
        'WAVE': changed((d) => d.setUint8(8, 0x58)),
        'fmt ': changed((d) => d.setUint8(12, 0x58)),
        'fmt size': changed((d) => d.setUint32(16, 15, Endian.little)),
        'PCM': changed((d) => d.setUint16(20, 2, Endian.little)),
        'channels': changed((d) => d.setUint16(22, 2, Endian.little)),
        'sampleRate': changed((d) => d.setUint32(24, 44100, Endian.little)),
        'byteRate': changed((d) => d.setUint32(28, 88200, Endian.little)),
        'blockAlign': changed((d) => d.setUint16(32, 4, Endian.little)),
        'bits': changed((d) => d.setUint16(34, 24, Endian.little)),
        'data id': changed((d) => d.setUint8(36, 0x58)),
        'data size': changed((d) => d.setUint32(40, 1919, Endian.little)),
        'RIFF size': changed((d) => d.setUint32(4, 35 + 1920, Endian.little)),
      };
      for (final entry in variants.entries) {
        expect(
          WavCleanup.matchesWavHeader(
            header: entry.value,
            wavBytes: 1964,
            opusBytes: opusFrameBytes,
          ),
          isFalse,
          reason: entry.key,
        );
      }

      expect(
        WavCleanup.matchesWavHeader(
          header: base.sublist(0, 43),
          wavBytes: 1964,
          opusBytes: opusFrameBytes,
        ),
        isFalse,
      );
      expect(
        WavCleanup.matchesWavHeader(
          header: base,
          wavBytes: 1963,
          opusBytes: opusFrameBytes,
        ),
        isFalse,
      );
      expect(
        WavCleanup.matchesWavHeader(
          header: base,
          wavBytes: 1964,
          opusBytes: 161,
        ),
        isFalse,
      );
      expect(
        WavCleanup.matchesWavHeader(header: base, wavBytes: 1964, opusBytes: 0),
        isFalse,
      );
      expect(
        WavCleanup.matchesWavHeader(header: base, wavBytes: 44, opusBytes: 160),
        isFalse,
      );
    });

    test('readOpusFingerprint needs at least 64 readable bytes', () async {
      final short = File(p.join(dir.path, 'short.opus'))
        ..writeAsBytesSync(Uint8List(63));
      expect(await WavCleanup.readOpusFingerprint(short), isNull);

      final exact = File(
        p.join(dir.path, 'exact.opus'),
      )..writeAsBytesSync(Uint8List.fromList(List<int>.generate(64, (i) => i)));
      final fingerprint = await WavCleanup.readOpusFingerprint(exact);
      expect(fingerprint, isNotNull);
      expect(fingerprint!.bytes, 64);
      expect(fingerprint.head, hasLength(64));
      expect(fingerprint.tail, hasLength(64));
      expect(fingerprint.head, fingerprint.tail);

      expect(
        await WavCleanup.readOpusFingerprint(
          File(p.join(dir.path, 'gone.opus')),
        ),
        isNull,
      );
    });

    test('sameBytes compares content, not identity', () {
      expect(WavCleanup.sameBytes(const [1, 2], const [1, 2]), isTrue);
      expect(WavCleanup.sameBytes(const [1, 2], const [1, 3]), isFalse);
      expect(WavCleanup.sameBytes(const [1], const [1, 2]), isFalse);
    });
  });

  group('verifyCandidate', () {
    test('passes on unchanged files and refreshes the proof', () async {
      final pair = writeWavPair(dir, 2017);
      final plan = await evaluate();
      final candidate = plan.candidates.single;

      final check = await WavCleanup.verifyCandidate(candidate);
      expect(check.passed, isTrue);
      expect(check.skip, isNull);
      expect(check.candidate!.wavPath, pair.wavPath);
      expect(check.candidate!.proof.wavBytes, candidate.proof.wavBytes);
      expect(
        check.candidate!.proof.fingerprint.matches(candidate.proof.fingerprint),
        isTrue,
      );
    });

    test('a changed WAV mtime fails closed', () async {
      final pair = writeWavPair(dir, 2018);
      final plan = await evaluate();
      final candidate = plan.candidates.single;

      setModified(
        File(pair.wavPath),
        candidate.proof.wavModified.add(const Duration(seconds: 2)),
      );

      final check = await WavCleanup.verifyCandidate(candidate);
      expect(check.passed, isFalse);
      expect(check.skip!.reason, WavCleanupSkipReason.changedWhileChecking);
    });

    test('same-size, same-mtime Opus content change fails closed', () async {
      final pair = writeWavPair(dir, 2019);
      final plan = await evaluate();
      final candidate = plan.candidates.single;

      final opus = File(pair.opusPath);
      final modified = opus.lastModifiedSync();
      final replacement = List<int>.filled(opus.lengthSync(), 0xA7);
      opus.writeAsBytesSync(replacement, flush: true);
      setModified(opus, modified);

      final check = await WavCleanup.verifyCandidate(candidate);
      expect(check.passed, isFalse);
      expect(check.skip!.reason, WavCleanupSkipReason.changedWhileChecking);
    });

    test('a vanished WAV fails closed', () async {
      final pair = writeWavPair(dir, 2020);
      final plan = await evaluate();
      final candidate = plan.candidates.single;
      File(pair.wavPath).deleteSync();

      final check = await WavCleanup.verifyCandidate(candidate);
      expect(check.passed, isFalse);
      expect(check.skip!.reason, WavCleanupSkipReason.unreadable);
    });
  });

  group('WavStorageBreakdown', () {
    test('empty breakdown has no files and no reclaimable bytes', () {
      const breakdown = WavStorageBreakdown.empty;
      expect(breakdown.hasFiles, isFalse);
      expect(breakdown.hasReclaimable, isFalse);
      expect(breakdown.count, 0);
      expect(breakdown.reclaimableBytes, 0);
    });

    test('wavLabel shows the WAV count and reclaimable size', () {
      const summary = StorageSummary(
        deviceUsedKb: null,
        deviceTotalKb: null,
        localCount: 3,
        localBytes: 1024,
        pendingDeletes: 0,
        autoDeleteEnabled: true,
        wav: WavStorageBreakdown(
          count: 9,
          bytes: 1902048396,
          reclaimableCount: 9,
          reclaimableBytes: 1902048396,
        ),
      );
      expect(summary.wavLabel, 'WAV 9 · 可清理约 1.8 GB');
      expect(summary.localLabel, '3 个 · 1.0 KB');

      const empty = StorageSummary(
        deviceUsedKb: null,
        deviceTotalKb: null,
        localCount: 0,
        localBytes: 0,
        pendingDeletes: 0,
        autoDeleteEnabled: false,
      );
      expect(empty.wavLabel, 'WAV 0 · 可清理约 0 B');
      expect(empty.wav.hasFiles, isFalse);
    });
  });

  // The cleanup path must stay a local-file operation: no BLE, no device delete
  // intent, no settings write. `executeWavCleanup` lives in the controller, but
  // the rules/store/sheet files are the new surface and must not reach for the
  // device side on their own.
  group('source isolation', () {
    const files = [
      'lib/state/wav_cleanup.dart',
      'lib/state/wav_cleanup_marker_store.dart',
      'lib/ui/widgets/wav_cleanup_sheet.dart',
    ];
    const forbiddenImports = [
      'ble/',
      'realtime_stream',
      'app_settings_store',
      'device_store',
      'device_delete_policy',
    ];
    const forbiddenTokens = [
      'autoDeleteDeviceRecordings',
      'pendingDeviceDeletes',
      '_pendingDeviceDeletes',
    ];

    test(
      'rules, marker store and sheet do not import device/settings layers',
      () {
        for (final path in files) {
          final source = File(path).readAsStringSync();
          final imports = RegExp(
            r"^import\s+'([^']+)'",
            multiLine: true,
          ).allMatches(source).map((match) => match.group(1)!).toList();
          for (final forbidden in forbiddenImports) {
            expect(
              imports.where((import) => import.contains(forbidden)),
              isEmpty,
              reason: '$path must not import $forbidden',
            );
          }
          for (final token in forbiddenTokens) {
            expect(
              source.contains(token),
              isFalse,
              reason: '$path must not mention $token',
            );
          }
        }
      },
    );

    test('the marker lives under exports/.wav-cleanup and is never a WAV', () {
      final source = File('lib/state/wav_cleanup_marker_store.dart')
          .readAsStringSync();
      expect(source, contains("directoryName = '.wav-cleanup'"));
      expect(
        File('lib/state/wav_cleanup.dart').readAsStringSync(),
        contains('isSupportedExportPath'),
      );
    });
  });
}
