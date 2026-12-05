import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('local exports are deduplicated and sorted newest first', () {
    final paths = ExportCatalog.newestPathsFirst([
      '/exports/1710000000.opus.bin',
      '/exports/1730000000.opus',
      '/exports/1710000000.opus',
      '/exports/1720000000.opus',
    ]);

    expect(paths, [
      '/exports/1730000000.opus',
      '/exports/1720000000.opus',
      '/exports/1710000000.opus',
    ]);
  });

  test('standard WAV is preferred over raw Opus for the same recording', () {
    final result = ExportCatalog.newestPathsFirst([
      '/exports/1730000000.opus',
      '/exports/1730000000.wav',
    ]);

    expect(result, ['/exports/1730000000.wav']);
  });

  test('renamed exports retain their device file id and extension', () {
    final renamed = ExportCatalog.renamedFileName(
      '/exports/1730000000.opus.bin',
      'Customer interview',
    );

    expect(renamed, '1730000000_Customer interview.opus.bin');
    expect(ExportCatalog.isSupportedExportPath('/exports/$renamed'), isTrue);
    expect(ExportCatalog.fileIdFromPath(renamed), 1730000000);
    expect(
      ExportCatalog.editableLabelFromPath('/exports/$renamed'),
      'Customer interview',
    );
  });

  test('renamed exports reject unsafe filenames', () {
    expect(
      () => ExportCatalog.renamedFileName('/exports/173.wav', '../meeting'),
      throwsArgumentError,
    );
  });

  test('unexported device recordings are newest first', () {
    final missing = ExportCatalog.unexportedNewestFirst(
      [
        OfflineFileEntry(fileId: 100, sizeBytes: 160),
        OfflineFileEntry(fileId: 300, sizeBytes: 160),
        OfflineFileEntry(fileId: 200, sizeBytes: 160),
      ],
      {200},
    );

    expect(missing.map((file) => file.fileId), [300, 100]);
  });

  // ── A1 canonical vs quarantined names ─────────────────────────────────

  test('the canonical fresh/resume path parses, sorts and renames', () {
    const canonical = '/exports/1730000000.opus';
    expect(ExportCatalog.isSupportedExportPath(canonical), isTrue);
    expect(ExportCatalog.fileIdFromPath(canonical), 1730000000);
    expect(
      ExportCatalog.editableLabelFromPath(canonical),
      '',
      reason: 'an unlabelled canonical take shows no custom name',
    );

    final renamed =
        ExportCatalog.renamedFileName(canonical, '客户拜访 2026-03');
    expect(renamed, '1730000000_客户拜访 2026-03.opus');
    expect(ExportCatalog.isSupportedExportPath('/exports/$renamed'), isTrue);
    expect(
      ExportCatalog.editableLabelFromPath('/exports/$renamed'),
      '客户拜访 2026-03',
    );

    // The canonical name and its WAV conversion still collapse to one row,
    // with the playable WAV preferred.
    expect(
      ExportCatalog.newestPathsFirst([
        renamed,
        '/exports/1730000000.wav',
        '/exports/1730000000.opus',
      ]),
      ['/exports/1730000000.wav'],
    );
  });

  test('quarantined take names are never library rows', () {
    const names = [
      '/exports/1730000000.quarantined-1710000000123-1795397447000000.opus',
      '/exports/1730000000.quarantined-legacy-1795397447000000.opus',
      '/exports/1730000000.quarantined-1710000000123-1795397447000000.wav',
      '/exports/1730000000.quarantined-1710000000123-1795397447000000.opus.incomplete',
      '/exports/1730000000.quarantined-1710000000123-1795397447000000.opus.key.json',
    ];
    for (final path in names) {
      expect(
        ExportCatalog.isSupportedExportPath(path),
        isFalse,
        reason: '$path must not be listed as the current take',
      );
      // The origin stays readable for diagnostics/manual restore, even though
      // the name is not scannable.
      expect(ExportCatalog.fileIdFromPath(path), isNotNull);
    }

    // The library scan filters before it groups by id. Doing it in the other
    // order would let a quarantined name replace or duplicate the canonical
    // row (the newest timestamp-shaped id still wins).
    final scanned = <String>[
      names[0],
      names[2],
      '/exports/1730000000.opus',
      '/exports/1730000000.wav',
    ];
    final visible = scanned
        .where(ExportCatalog.isSupportedExportPath)
        .toList();
    expect(visible, [
      '/exports/1730000000.opus',
      '/exports/1730000000.wav',
    ]);
    expect(ExportCatalog.newestPathsFirst(visible), [
      '/exports/1730000000.wav',
    ]);
  });

  test('quarantine content is kept out by the scan, not by its file name',
      () {
    expect(
      ExportCatalog.isSupportedExportPath('/exports/.quarantine'),
      isFalse,
    );
    expect(ExportCatalog.fileIdFromPath('/exports/.quarantine'), isNull);
    expect(
      ExportCatalog.isSupportedExportPath(
        '/exports/.quarantine/1730000000.opus',
      ),
      isTrue,
      reason: 'the name alone is supported; only a non-recursive scan keeps '
          'quarantine content out of the library',
    );
  });

  // ── S4: encrypted `.opus.bin` — a row for delete, never playback ──────

  group('encrypted raw `.opus.bin`', () {
    test('only the `.opus.bin` suffix is ciphertext', () {
      expect(
        ExportCatalog.isEncryptedRawPath('/exports/1730000000.opus.bin'),
        isTrue,
      );
      expect(
        ExportCatalog.isEncryptedRawPath(
          '/exports/1730000000_Raw 备份.opus.bin',
        ),
        isTrue,
      );
      for (final path in const [
        '/exports/1730000000.opus',
        '/exports/1730000000.wav',
        '/exports/1730000000.ogg',
        '/exports/1730000000.opus.bin.ogg',
        '/exports/1730000000.ogg.tmp',
      ]) {
        expect(
          ExportCatalog.isEncryptedRawPath(path),
          isFalse,
          reason: '$path is not the encrypted raw artifact',
        );
      }
    });

    test('it stays in the catalogue so delete/diagnosis keeps an entry', () {
      const bin = '/exports/1730000000.opus.bin';
      expect(
        ExportCatalog.isSupportedExportPath(bin),
        isTrue,
        reason: 'hiding the row would remove its only delete entry',
      );
      expect(ExportCatalog.fileIdFromPath(bin), 1730000000);
      expect(ExportCatalog.editableLabelFromPath(bin), '');

      // Even as the only local file, the ciphertext keeps one stable row.
      expect(ExportCatalog.newestPathsFirst([bin]), [bin]);
      expect(
        ExportCatalog.newestPathsFirst(['/exports/1730000000_Raw.opus.bin']),
        ['/exports/1730000000_Raw.opus.bin'],
      );
    });

    test('a decrypted `.opus` or `.wav` wins the one-row collapse', () {
      const bin = '/exports/1730000000.opus.bin';
      expect(
        ExportCatalog.newestPathsFirst([bin, '/exports/1730000000.opus']),
        ['/exports/1730000000.opus'],
        reason: 'the canonical Opus is the current take; the .bin is fallback',
      );
      expect(
        ExportCatalog.newestPathsFirst([
          bin,
          '/exports/1730000000.opus',
          '/exports/1730000000.wav',
        ]),
        ['/exports/1730000000.wav'],
      );
    });

    test('`.ogg` sidecars and scratch names are never library rows', () {
      for (final path in const [
        '/exports/1730000000.ogg',
        '/exports/1730000000_会议.ogg',
        '/exports/1730000000.opus.bin.ogg',
        '/exports/1730000000.ogg.tmp',
        '/exports/1730000000.ogg.tmp.3',
      ]) {
        expect(
          ExportCatalog.isSupportedExportPath(path),
          isFalse,
          reason: '$path is a playback sidecar, not a recording row',
        );
        // The origin stays readable for cleanup/rename bookkeeping.
        expect(ExportCatalog.fileIdFromPath(path), 1730000000);
      }
    });
  });

  test('fresh and resumed canonical takes sort by id independently', () {
    // A fresh take after a stop writes a second canonical name for a *new*
    // device file id; both rows must survive. A paused/resumed take keeps its
    // single canonical row.
    final paths = ExportCatalog.newestPathsFirst([
      '/exports/1700000001.opus', // paused/resumed take
      '/exports/1700000002.opus', // take started after the stop
      '/exports/1700000001.wav', // conversion of the first take
    ]);
    expect(paths, [
      '/exports/1700000002.opus',
      '/exports/1700000001.wav',
    ]);

    // A `.incomplete` diagnostic (suspect take) is not a library row either.
    expect(
      ExportCatalog.isSupportedExportPath(
        '/exports/1700000003.opus.incomplete',
      ),
      isFalse,
    );
  });
}
