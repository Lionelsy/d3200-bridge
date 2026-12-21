// Protocol models localize fallback titles and bound-device subtitles while
// keeping timestamps, identifiers, MACs and the ` · ` separator verbatim.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('OfflineFileEntry.title falls back to the localized label', () {
    OfflineFileEntry entry(int id) => OfflineFileEntry(
      fileId: id,
      sizeBytes: OfflineFileEntry.listUnitsPerFrame,
    );

    expect(entry(42).title, '文件 42');
    expect(entry(42).title, zh.protocolFileLabel(42));
    // Exactly 1e9 is outside the strict timestamp range.
    expect(entry(1000000000).title, '文件 1000000000');
    expect(entry(1000000000).title, zh.protocolFileLabel(1000000000));

    AppL10n.apply(const Locale('en'));
    expect(entry(42).title, 'File 42');
    expect(entry(42).title, en.protocolFileLabel(42));
    expect(entry(1000000000).title, 'File 1000000000');
    expect(_cjk.hasMatch(entry(42).title), isFalse);
    expect(entry(42).title, isNot('文件 42'));
  });

  test('timestamp-shaped ids keep the numeric date title in both locales', () {
    const id = 1783917051;
    final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
    final expected =
        '${date.year}-${date.month.toString().padLeft(2, '0')}-'
        '${date.day.toString().padLeft(2, '0')} '
        '${date.hour.toString().padLeft(2, '0')}:'
        '${date.minute.toString().padLeft(2, '0')}';
    final entry = OfflineFileEntry(
      fileId: id,
      sizeBytes: OfflineFileEntry.listUnitsPerFrame,
    );

    expect(entry.title, expected);
    expect(entry.title, isNot(zh.protocolFileLabel(id)));
    AppL10n.apply(const Locale('en'));
    expect(entry.title, expected);
    expect(entry.title, isNot(en.protocolFileLabel(id)));
  });

  test('ScannedDevice.subtitle localizes only the bound suffix', () {
    final full = ScannedDevice(
      id: 'id-1',
      name: 'soundcore Work',
      rssi: -50,
      productCode: 'D3200',
      macAddress: 'AA:BB:CC:DD:EE:FF',
      isBoundAdvertised: true,
      isD3200: true,
    );
    expect(full.subtitle, 'D3200 · AA:BB:CC:DD:EE:FF · 已绑定');
    expect(full.subtitle, 'D3200 · AA:BB:CC:DD:EE:FF · ${zh.deviceBound}');

    final short = ScannedDevice(
      id: 'dev-1',
      name: 'soundcore Work',
      rssi: -50,
      isBoundAdvertised: true,
    );
    expect(short.subtitle, 'dev-1 · 已绑定');

    AppL10n.apply(const Locale('en'));
    expect(full.subtitle, 'D3200 · AA:BB:CC:DD:EE:FF · Bound');
    expect(full.subtitle, 'D3200 · AA:BB:CC:DD:EE:FF · ${en.deviceBound}');
    expect(short.subtitle, 'dev-1 · Bound');
    expect(short.subtitle, isNot('dev-1 · 已绑定'));
    expect(_cjk.hasMatch(full.subtitle), isFalse);
    expect(full.displayName, 'soundcore Work');
  });

  test('unbound devices keep the separator layout without a suffix', () {
    final device = ScannedDevice(
      id: 'dev-2',
      name: 'soundcore Work',
      rssi: -60,
      productCode: 'D3200',
    );
    expect(device.subtitle, 'D3200 · dev-2');
    AppL10n.apply(const Locale('en'));
    expect(device.subtitle, 'D3200 · dev-2');
    expect(device.subtitle, isNot(contains(en.deviceBound)));
  });
}
