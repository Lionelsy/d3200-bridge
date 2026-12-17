import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/file_library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FileLibrary.localPaths', () {
    const pathNewest = '/tmp/1783917053_b.wav';
    const pathOldest = '/tmp/1783917051_a10.wav';
    const pathMiddle = '/tmp/1783917052_a2.wav';
    const pathWithoutId = '/tmp/no-id.wav';
    const paths = [pathNewest, pathOldest, pathMiddle, pathWithoutId];
    final transcripts = <String, String>{pathOldest: '说话人 1：讨论季度 Budget'};
    final durations = <String, Duration>{
      pathNewest: const Duration(seconds: 3),
      pathMiddle: const Duration(seconds: 1),
      pathWithoutId: const Duration(seconds: 2),
    };
    Duration? durationForPath(String path) => durations[path];

    test('empty query keeps every path and still sorts', () {
      final newest = FileLibrary.localPaths(
        paths: paths,
        query: '',
        transcriptsByPath: transcripts,
        sort: RecordingSort.newest,
        durationForPath: durationForPath,
      );
      expect(newest, [pathNewest, pathMiddle, pathOldest, pathWithoutId]);

      final byName = FileLibrary.localPaths(
        paths: paths,
        query: '   ',
        transcriptsByPath: transcripts,
        sort: RecordingSort.name,
        durationForPath: durationForPath,
      );
      expect(byName, [pathMiddle, pathOldest, pathNewest, pathWithoutId]);
    });

    test('matches title, path and transcript, case-insensitively', () {
      List<String> search(String query) => FileLibrary.localPaths(
        paths: paths,
        query: query,
        transcriptsByPath: transcripts,
        sort: RecordingSort.newest,
        durationForPath: durationForPath,
      );

      expect(search('a10'.toUpperCase()), [pathOldest]);
      expect(search('1783917052'), [pathMiddle]);
      expect(search('budget'), [pathOldest]);
      expect(search('季度'), [pathOldest]);
      expect(search('missing'), isEmpty);
    });

    test('matches the text the caller displays for a row', () {
      final displayed = <String, String>{
        pathWithoutId: '2026/07/13 12:30\n设备端转写',
      };
      final result = FileLibrary.localPaths(
        paths: paths,
        query: '2026/07/13',
        transcriptsByPath: transcripts,
        sort: RecordingSort.newest,
        durationForPath: durationForPath,
        displayTextForPath: (path) => displayed[path],
      );
      expect(result, [pathWithoutId]);
    });

    test('oldest is the reverse of newest for parsable ids', () {
      final oldest = FileLibrary.localPaths(
        paths: paths,
        query: '',
        transcriptsByPath: transcripts,
        sort: RecordingSort.oldest,
        durationForPath: durationForPath,
      );
      expect(oldest, [pathOldest, pathMiddle, pathNewest, pathWithoutId]);
    });

    test('duration sorts descending with unknown and zero last', () {
      final byDuration = FileLibrary.localPaths(
        paths: paths,
        query: '',
        transcriptsByPath: transcripts,
        sort: RecordingSort.duration,
        durationForPath: (path) =>
            path == pathOldest ? Duration.zero : durationForPath(path),
      );
      expect(byDuration, [pathNewest, pathWithoutId, pathMiddle, pathOldest]);
    });

    test('equal labels fall back to the path so order is repeatable', () {
      const first = '/tmp/1783917051_同名.wav';
      const second = '/tmp/1783917052_同名.wav';
      final once = FileLibrary.localPaths(
        paths: [second, first],
        query: '',
        transcriptsByPath: const {},
        sort: RecordingSort.name,
      );
      final twice = FileLibrary.localPaths(
        paths: [first, second],
        query: '',
        transcriptsByPath: const {},
        sort: RecordingSort.name,
      );
      expect(once, [first, second]);
      expect(twice, once);
    });
  });

  group('FileLibrary.isNewestOrdered', () {
    test('accepts the catalog order, including id-less paths last', () {
      expect(FileLibrary.isNewestOrdered(const <String>[]), isTrue);
      expect(FileLibrary.isNewestOrdered(const ['/tmp/1783917052.wav']), isTrue);
      expect(
        FileLibrary.isNewestOrdered(const [
          '/tmp/1783917052_b.wav',
          '/tmp/1783917051_a.wav',
          '/tmp/no-id.wav',
        ]),
        isTrue,
      );
    });

    test('rejects older ids first and id-less paths before ids', () {
      expect(
        FileLibrary.isNewestOrdered(const [
          '/tmp/1783917051_a.wav',
          '/tmp/1783917052_b.wav',
        ]),
        isFalse,
      );
      expect(
        FileLibrary.isNewestOrdered(const [
          '/tmp/no-id.wav',
          '/tmp/1783917052_b.wav',
        ]),
        isFalse,
      );
    });

    test('id-less and duplicate-id ties use the same label fallback as sort', () {
      const noIdA = '/tmp/no-id-a.wav';
      const noIdB = '/tmp/no-id-b.wav';
      expect(FileLibrary.isNewestOrdered(const [noIdA, noIdB]), isTrue);
      expect(FileLibrary.isNewestOrdered(const [noIdB, noIdA]), isFalse);

      const sameIdA = '/tmp/1783917051_a.wav';
      const sameIdB = '/tmp/1783917051_b.wav';
      expect(FileLibrary.isNewestOrdered(const [sameIdA, sameIdB]), isTrue);
      expect(FileLibrary.isNewestOrdered(const [sameIdB, sameIdA]), isFalse);
    });
  });

  group('FileLibrary local rows after a take switch', () {
    // What the disk scan yields after a fresh take for a reused id: the new
    // canonical file plus everything the stream moved to `.quarantine`.
    const newCanonical = '/exports/1700000302.opus';
    const oldCanonicalQuarantine =
        '/exports/.quarantine/1700000301.quarantined-900301-1795397447000000.opus';
    const oldWavQuarantine =
        '/exports/.quarantine/1700000301.quarantined-900301-1795397447000000.wav';
    const oldKeyQuarantine =
        '/exports/.quarantine/1700000301.quarantined-900301-1795397447000000.opus.key.json';
    const resumedCanonical = '/exports/1700000303.opus';

    List<String> visibleOf(List<String> scanned) => FileLibrary.localPaths(
      paths: scanned
          .where(ExportCatalog.isSupportedExportPath)
          .toList(),
      query: '',
      transcriptsByPath: const {},
      sort: RecordingSort.newest,
    );

    test('a quarantined old take never becomes a library row', () {
      final visible = visibleOf(const [
        newCanonical,
        oldCanonicalQuarantine,
        oldWavQuarantine,
        oldKeyQuarantine,
      ]);
      expect(visible, [newCanonical]);
      expect(
        visible.any((path) => path.contains('1700000301')),
        isFalse,
        reason: 'the superseded take is only preserved for recovery',
      );
    });

    test('fresh and resumed canonical rows sort together', () {
      // A paused/resumed take keeps one row; a take started after a stop adds
      // another. Both are ordinary canonical names.
      final visible = visibleOf(const [
        newCanonical,
        resumedCanonical,
        oldCanonicalQuarantine,
      ]);
      expect(visible, [resumedCanonical, newCanonical]);
      expect(FileLibrary.isNewestOrdered(visible), isTrue);
    });

    test('search sees the new take label, not a quarantined one', () {
      const renamed = '/exports/1700000302_新录音.opus';
      final matches = FileLibrary.localPaths(
        paths: [renamed, oldCanonicalQuarantine]
            .where(ExportCatalog.isSupportedExportPath)
            .toList(),
        query: '新录音',
        transcriptsByPath: const {},
        sort: RecordingSort.newest,
      );
      expect(matches, [renamed]);
      expect(
        FileLibrary.localPaths(
          paths: [oldCanonicalQuarantine]
              .where(ExportCatalog.isSupportedExportPath)
              .toList(),
          query: 'quarantined',
          transcriptsByPath: const {},
          sort: RecordingSort.newest,
        ),
        isEmpty,
      );
    });
  });

  group('FileLibrary.deviceFiles', () {
    final older = OfflineFileEntry(fileId: 1700000000, sizeBytes: 3200);
    final newer = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final empty = OfflineFileEntry(fileId: 1700000200, sizeBytes: 0);
    final files = [older, newer, empty];

    test('empty query keeps every file and sorts by file id', () {
      final newest = FileLibrary.deviceFiles(
        files: files,
        query: '',
        sort: RecordingSort.newest,
      );
      expect(newest.map((f) => f.fileId), [
        empty.fileId,
        newer.fileId,
        older.fileId,
      ]);
      final oldest = FileLibrary.deviceFiles(
        files: files,
        query: '',
        sort: RecordingSort.oldest,
      );
      expect(oldest.map((f) => f.fileId), [
        older.fileId,
        newer.fileId,
        empty.fileId,
      ]);
    });

    test('matches title, file id and size label', () {
      List<int> search(String query) => FileLibrary.deviceFiles(
        files: files,
        query: query,
        sort: RecordingSort.newest,
      ).map((f) => f.fileId).toList();

      expect(search(older.title), [older.fileId]);
      expect(search('${newer.fileId}'), [newer.fileId]);
      expect(search('25.0 KB'), [older.fileId]);
      expect(search('nothing'), isEmpty);
    });

    test('duration unknown (zero) goes last and ties stay stable', () {
      final byDuration = FileLibrary.deviceFiles(
        files: files,
        query: '',
        sort: RecordingSort.duration,
      );
      expect(byDuration.map((f) => f.fileId), [
        older.fileId,
        newer.fileId,
        empty.fileId,
      ]);

      final sameMinuteA = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
      final sameMinuteB = OfflineFileEntry(fileId: 1700000030, sizeBytes: 160);
      expect(sameMinuteA.title, sameMinuteB.title);
      final byName = FileLibrary.deviceFiles(
        files: [sameMinuteB, sameMinuteA],
        query: '',
        sort: RecordingSort.name,
      );
      expect(byName.map((f) => f.fileId), [
        sameMinuteA.fileId,
        sameMinuteB.fileId,
      ]);
    });
  });
}
