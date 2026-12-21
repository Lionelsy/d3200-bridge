// StorageSummary labels follow the active locale, while the device byte
// formatting and the explicit-l10n projection stay pure.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

const _summary = StorageSummary(
  deviceUsedKb: 1258291,
  deviceTotalKb: 8388608,
  localCount: 12,
  localBytes: 47841280,
  pendingDeletes: 2,
  autoDeleteEnabled: true,
  wav: WavStorageBreakdown(
    count: 9,
    bytes: 9 * 1920,
    reclaimableCount: 9,
    reclaimableBytes: 1887436800,
    opusCount: 9,
    opusBytes: 9 * 160,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh getters keep the legacy bytes', () {
    expect(_summary.localLabel, '12 个 · 45.6 MB');
    expect(_summary.pendingLabel, '待自动删除 2');
    expect(_summary.wavLabel, 'WAV 9 · 可清理约 1.8 GB');
    expect(_summary.deviceLabel, '1.2 GB / 8.0 GB');
    expect(
      _summary.localLabel,
      zh.storageLocalSummary(12, StorageSummary.formatBytes(47841280)),
    );
  });

  test('en getters use generated copy with no CJK', () {
    AppL10n.apply(const Locale('en'));
    final local = _summary.localLabel;
    final pending = _summary.pendingLabel;
    final wav = _summary.wavLabel;

    expect(local, en.storageLocalSummary(12, '45.6 MB'));
    expect(pending, en.storagePendingDeleteLabel(2));
    expect(wav, en.storageWavSummary(9, '1.8 GB'));
    for (final value in <String>[local, pending, wav]) {
      expect(_cjk.hasMatch(value), isFalse, reason: value);
      expect(value, isNot('12 个 · 45.6 MB'));
    }
    expect(_summary.deviceLabel, '1.2 GB / 8.0 GB');
  });

  test('propagation follows runtime locale changes and explicit l10n', () {
    expect(_summary.localLabelFor(en), en.storageLocalSummary(12, '45.6 MB'));
    expect(_summary.pendingLabelFor(en), en.storagePendingDeleteLabel(2));
    expect(_summary.wavLabelFor(en), en.storageWavSummary(9, '1.8 GB'));

    AppL10n.apply(const Locale('en'));
    expect(_summary.localLabel, _summary.localLabelFor(en));
    expect(
      _summary.localLabelFor(zh),
      zh.storageLocalSummary(12, '45.6 MB'),
    );

    AppL10n.apply(const Locale('zh'));
    expect(_summary.pendingLabel, zh.storagePendingDeleteLabel(2));
  });

  test('zero counts and byte formatting stay identical across locales', () {
    const empty = StorageSummary(
      deviceUsedKb: null,
      deviceTotalKb: null,
      localCount: 0,
      localBytes: 0,
      pendingDeletes: 0,
      autoDeleteEnabled: false,
    );
    final zhLocal = empty.localLabel;
    final zhPending = empty.pendingLabel;
    final zhWav = empty.wavLabel;
    expect(zhLocal, '0 个 · 0 B');
    expect(zhPending, '待自动删除 0');
    expect(zhWav, 'WAV 0 · 可清理约 0 B');

    AppL10n.apply(const Locale('en'));
    expect(empty.localLabel, en.storageLocalSummary(0, '0 B'));
    expect(empty.pendingLabel, en.storagePendingDeleteLabel(0));
    expect(empty.wavLabel, en.storageWavSummary(0, '0 B'));
    expect(empty.deviceLabel, '—');
    expect(StorageSummary.formatBytes(0), '0 B');
    expect(StorageSummary.formatBytes(1024), '1.0 KB');
  });
}
