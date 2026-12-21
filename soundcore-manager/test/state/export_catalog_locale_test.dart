// ExportCatalog locale behavior: label validation and renamed-file errors
// keep the legacy Chinese bytes under zh and follow the generated English copy
// without translating file names, ids, or extensions.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh validation messages keep the legacy bytes', () {
    expect(ExportCatalog.validateLabel('   '), '请输入文件名');
    expect(ExportCatalog.validateLabel('a' * 101), '文件名不能超过 100 个字符');
    expect(
      ExportCatalog.validateLabel('bad/name'),
      '文件名不能包含 \\ / : * ? " < > |',
    );
    expect(ExportCatalog.validateLabel('bad\\name'), zh.exportLabelInvalidChars);
    expect(ExportCatalog.validateLabel('bad:name'), zh.exportLabelInvalidChars);
    expect(ExportCatalog.validateLabel(''), zh.exportLabelEmpty);
    expect(ExportCatalog.validateLabel('周会'), isNull);
    expect(ExportCatalog.validateLabel('  trimmed  '), isNull);
    expect(ExportCatalog.validateLabel('a' * 100), isNull);
  });

  test('en validation messages use generated copy and contain no CJK', () {
    AppL10n.apply(const Locale('en'));
    expect(ExportCatalog.validateLabel('   '), en.exportLabelEmpty);
    expect(ExportCatalog.validateLabel('a' * 101), en.exportLabelTooLong);
    expect(ExportCatalog.validateLabel('bad/name'), en.exportLabelInvalidChars);
    expect(ExportCatalog.validateLabel('a' * 100), isNull);

    final values = <String>[
      en.exportLabelEmpty,
      en.exportLabelTooLong,
      en.exportLabelInvalidChars,
    ];
    for (final value in values) {
      expect(_cjk.hasMatch(value), isFalse, reason: value);
      expect(value, isNot(zh.exportLabelEmpty));
      expect(value, isNot(zh.exportLabelTooLong));
      expect(value, isNot(zh.exportLabelInvalidChars));
    }
  });

  test('explicit l10n overrides the runtime locale in both directions', () {
    final zhError = ExportCatalog.validateLabel('bad/name', l10n: zh);
    final enError = ExportCatalog.validateLabel('bad/name', l10n: en);
    expect(zhError, zh.exportLabelInvalidChars);
    expect(enError, en.exportLabelInvalidChars);
    expect(enError, isNot(zhError));

    AppL10n.apply(const Locale('en'));
    expect(
      ExportCatalog.validateLabel('bad/name', l10n: zh),
      zh.exportLabelInvalidChars,
    );
    expect(ExportCatalog.validateLabel('bad/name'), en.exportLabelInvalidChars);
  });

  test('renamedFileName keeps id prefix, trimmed label and suffix', () {
    expect(
      ExportCatalog.renamedFileName('/tmp/1783917051_Old.opus', ' 新名字 '),
      '1783917051_新名字.opus',
    );
    expect(
      ExportCatalog.renamedFileName('/tmp/1783917051_Old.opus.bin', 'Raw'),
      '1783917051_Raw.opus.bin',
    );
    expect(
      ExportCatalog.renamedFileName('/tmp/1783917051_Old.wav', 'Meeting'),
      '1783917051_Meeting.wav',
    );

    AppL10n.apply(const Locale('en'));
    expect(
      ExportCatalog.renamedFileName('/tmp/1783917051_Old.opus', ' 新名字 '),
      '1783917051_新名字.opus',
    );
    expect(
      ExportCatalog.renamedFileName('/tmp/1783917051_Old.wav', 'Meeting'),
      '1783917051_Meeting.wav',
    );
  });

  test('renamedFileName failures are ArgumentError in zh and en', () {
    void expectArgumentError(String path, String label, String expected) {
      expect(
        () => ExportCatalog.renamedFileName(path, label),
        throwsA(
          isA<ArgumentError>().having(
            (error) => error.message,
            'message',
            expected,
          ),
        ),
      );
    }

    expectArgumentError('/tmp/not-a-recording.opus', 'Name', '无法识别录音编号');
    expectArgumentError('/tmp/1783917051_Old.ogg', 'Name', '不支持此文件格式');
    expectArgumentError(
      '/tmp/1783917051_Old.opus',
      'bad/name',
      '文件名不能包含 \\ / : * ? " < > |',
    );

    AppL10n.apply(const Locale('en'));
    expectArgumentError(
      '/tmp/not-a-recording.opus',
      'Name',
      en.errorUnknownRecordingId,
    );
    expectArgumentError(
      '/tmp/1783917051_Old.ogg',
      'Name',
      en.exportUnsupportedFormat,
    );
    expectArgumentError(
      '/tmp/1783917051_Old.opus',
      'bad/name',
      en.exportLabelInvalidChars,
    );
    for (final value in <String>[
      en.errorUnknownRecordingId,
      en.exportUnsupportedFormat,
      en.exportLabelInvalidChars,
    ]) {
      expect(_cjk.hasMatch(value), isFalse, reason: value);
    }
  });

  test('editableLabelFromPath and supported-path checks stay locale neutral', () {
    expect(
      ExportCatalog.editableLabelFromPath('/tmp/1783917051_周会.opus'),
      '周会',
    );
    expect(
      ExportCatalog.isSupportedExportPath('/tmp/1783917051_周会.opus'),
      isTrue,
    );

    AppL10n.apply(const Locale('en'));
    expect(
      ExportCatalog.editableLabelFromPath('/tmp/1783917051_周会.opus'),
      '周会',
    );
    expect(
      ExportCatalog.isSupportedExportPath('/tmp/1783917051_周会.opus'),
      isTrue,
    );
  });
}
