import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// System-resource localization contract for the main menu and Info.plist.
///
/// Base.lproj is the English source (unsupported system languages fall back to
/// English), zh-Hans.lproj carries the Chinese overrides keyed by the xib
/// ObjectIDs, and InfoPlist.strings describes the four permission prompts.
void main() {
  String read(String path) => File(path).readAsStringSync();

  final RegExp cjk = RegExp(
    r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\u3000-\u303f\uff00-\uffef]',
  );

  final xib = read('macos/Runner/Base.lproj/MainMenu.xib');
  final mainMenuStrings = read(
    'macos/Runner/zh-Hans.lproj/MainMenu.strings',
  );

  /// Parses `"key" = "value";` pairs.
  Map<String, String> parseStrings(String source) {
    final entries = <String, String>{};
    final pattern = RegExp(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;');
    for (final match in pattern.allMatches(source)) {
      final key = match
          .group(1)!
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', '\\');
      final value = match
          .group(2)!
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', '\\');
      expect(
        entries.containsKey(key),
        isFalse,
        reason: 'duplicate .strings key: $key',
      );
      entries[key] = value;
    }
    return entries;
  }

  /// Title-bearing elements of the xib (`menuItem`, `menu`, `window`).
  List<({String id, String title})> titledElements(String source) {
    final elements = <({String id, String title})>[];
    for (final match in RegExp(
      r'<(?:menuItem|menu)\b[^>]*>|<window\b[^>]*>',
    ).allMatches(source)) {
      final tag = match.group(0)!;
      final title = RegExp(r'\btitle="([^"]*)"').firstMatch(tag);
      if (title == null) continue;
      final id = RegExp(r'\bid="([^"]+)"').firstMatch(tag);
      expect(id, isNotNull, reason: 'titled element without id: $tag');
      elements.add((id: id!.group(1)!, title: title.group(1)!));
    }
    return elements;
  }

  group('zh-Hans MainMenu.strings', () {
    late Map<String, String> entries;
    late List<({String id, String title})> elements;
    late Set<String> allIds;

    setUpAll(() {
      entries = parseStrings(mainMenuStrings);
      elements = titledElements(xib);
      allIds = RegExp(r'\bid="([^"]+)"')
          .allMatches(xib)
          .map((match) => match.group(1)!)
          .toSet();
    });

    test('every ObjectID.title entry points at an existing xib id', () {
      expect(entries, isNotEmpty);
      for (final key in entries.keys) {
        expect(
          key.endsWith('.title'),
          isTrue,
          reason: 'MainMenu.strings key "$key" must be <ObjectID>.title',
        );
        final objectId = key.substring(0, key.length - '.title'.length);
        expect(
          allIds.contains(objectId),
          isTrue,
          reason: 'MainMenu.strings entry "$key" has no matching xib id',
        );
      }
    });

    test('every titled xib element has exactly one zh-Hans entry', () {
      expect(elements, hasLength(64));
      final titledIds = elements.map((element) => element.id).toSet();
      expect(titledIds, hasLength(64));
      final entryIds = entries.keys
          .map((key) => key.substring(0, key.length - '.title'.length))
          .toSet();
      expect(
        entryIds,
        titledIds,
        reason: 'zh-Hans MainMenu.strings must cover every titled element '
            'and nothing else',
      );
      expect(entries, hasLength(64));
      for (final entry in entries.entries) {
        expect(
          entry.value.isNotEmpty,
          isTrue,
          reason: 'empty translation for ${entry.key}',
        );
      }
    });

    test('the Chinese titles are the verbatim pre-localization copy', () {
      for (final (id, zh) in const <(String, String)>[
        ('AYu-sK-qS6', 'Main Menu'),
        ('1Xt-HY-uBw', 'D3200 Bridge'),
        ('uQy-DD-JDr', 'D3200 Bridge'),
        ('5kV-Vb-QxS', '关于 D3200 Bridge'),
        ('NMo-om-nkz', '服务'),
        ('hz9-B4-Xy5', '服务'),
        ('Olw-nP-bQN', '隐藏 D3200 Bridge'),
        ('Vdr-fp-XzO', '隐藏其他'),
        ('Kd2-mp-pUS', '全部显示'),
        ('4sb-4s-VLi', '退出 D3200 Bridge'),
        ('5QF-Oa-p0T', '编辑'),
        ('W48-6f-4Dl', '编辑'),
        ('dRJ-4n-Yzg', '撤销'),
        ('6dh-zS-Vam', '重做'),
        ('uRl-iY-unG', '剪切'),
        ('x3v-GG-iWU', '拷贝'),
        ('gVA-U4-sdL', '粘贴'),
        ('WeT-3V-zwk', '粘贴并匹配样式'),
        ('pa3-QI-u2k', '删除'),
        ('Ruw-6m-B2m', '全选'),
        ('4EN-yA-p0u', '查找'),
        ('1b7-l0-nxx', '查找'),
        ('YEy-JH-Tfz', '查找并替换…'),
        ('q09-fT-Sye', '查找下一个'),
        ('OwM-mh-QMV', '查找上一个'),
        ('buJ-ug-pKt', '使用所选内容查找'),
        ('S0p-oC-mLd', '跳到所选内容'),
        ('Dv1-io-Yv7', '拼写和语法'),
        ('3IN-sU-3Bg', '拼写和语法'),
        ('HFo-cy-zxI', '显示拼写和语法'),
        ('hz2-CU-CR7', '立即检查文稿'),
        ('rbD-Rh-wIN', '键入时检查拼写'),
        ('mK6-2p-4JG', '检查拼写和语法'),
        ('78Y-hA-62v', '自动纠正拼写'),
        ('9ic-FL-obx', '替换'),
        ('FeM-D8-WVr', '替换'),
        ('z6F-FW-3nz', '显示替换'),
        ('9yt-4B-nSM', '智能拷贝/粘贴'),
        ('hQb-2v-fYv', '智能引号'),
        ('rgM-f4-ycn', '智能破折号'),
        ('cwL-P1-jid', '智能链接'),
        ('tRr-pd-1PS', '数据检测器'),
        ('HFQ-gK-NFA', '文本替换'),
        ('2oI-Rn-ZJC', '变换'),
        ('c8a-y6-VQd', '变换'),
        ('vmV-6d-7jI', '转换为大写'),
        ('d9M-CD-aMd', '转换为小写'),
        ('UEZ-Bs-lqG', '首字母大写'),
        ('xrE-MZ-jX0', '语音'),
        ('3rS-ZA-NoH', '语音'),
        ('Ynk-f8-cLZ', '开始朗读'),
        ('Oyz-dy-DGm', '停止朗读'),
        ('H8h-7b-M4v', '显示'),
        ('HyV-fh-RgO', '显示'),
        ('4J7-dP-txa', '进入全屏'),
        ('aUF-d1-5bR', '窗口'),
        ('Td7-aD-5lo', '窗口'),
        ('W22-Cl-001', '关闭窗口'),
        ('OY7-WF-poV', '最小化'),
        ('R4o-n2-Eq4', '缩放'),
        ('LE2-aR-0XJ', '全部置于顶层'),
        ('EPT-qC-fAb', '帮助'),
        ('rJ0-wn-3NY', '帮助'),
        ('QvC-M9-y7g', 'D3200 Bridge'),
      ]) {
        expect(
          entries['$id.title'],
          zh,
          reason: 'zh-Hans translation for $id drifted',
        );
      }
      // The dead Preferences entry must not be resurrected in the strings.
      expect(mainMenuStrings, isNot(contains('偏好设置')));
      expect(mainMenuStrings, isNot(contains('偏好')));
    });
  });

  group('Base MainMenu.xib', () {
    test('contains no Chinese literals or full-width punctuation', () {
      expect(
        cjk.hasMatch(xib),
        isFalse,
        reason: 'Base.lproj is the English source of truth',
      );
    });

    test('every visible title is English AppKit copy', () {
      final elements = titledElements(xib);
      expect(elements, hasLength(64));
      for (final element in elements) {
        expect(
          RegExp(r'^[\x20-\x7E\u2026]+$').hasMatch(element.title),
          isTrue,
          reason: 'Base title "${element.title}" must be printable English',
        );
      }
      final titles = elements.map((element) => element.title).toSet();
      expect(
        titles,
        containsAll(<String>[
          'Main Menu',
          'D3200 Bridge',
          'About D3200 Bridge',
          'Hide D3200 Bridge',
          'Hide Others',
          'Show All',
          'Quit D3200 Bridge',
          'Close',
          'Minimize',
          'Zoom',
          'Bring All to Front',
        ]),
      );
      // AppKit's US spelling is the standard title; keep the old UK variant
      // from sneaking back in.
      expect(titles, isNot(contains('Minimise')));
    });
  });

  group('Info.plist and InfoPlist.strings', () {
    final plist = read('macos/Runner/Info.plist');
    late Map<String, String> zhStrings;
    late Map<String, String> enStrings;
    setUpAll(() {
      zhStrings = parseStrings(
        read('macos/Runner/zh-Hans.lproj/InfoPlist.strings'),
      );
      enStrings = parseStrings(
        read('macos/Runner/en.lproj/InfoPlist.strings'),
      );
    });
    const usageKeys = <String>{
      'NSBluetoothAlwaysUsageDescription',
      'NSBluetoothPeripheralUsageDescription',
      'NSLocalNetworkUsageDescription',
      'NSMicrophoneUsageDescription',
    };

    test('CFBundleLocalizations advertises en and zh-Hans', () {
      final match = RegExp(
        r'<key>CFBundleLocalizations</key>\s*<array>(.*?)</array>',
        dotAll: true,
      ).firstMatch(plist);
      expect(match, isNotNull, reason: 'Info.plist lacks CFBundleLocalizations');
      final locales = RegExp(r'<string>([^<]+)</string>')
          .allMatches(match!.group(1)!)
          .map((entry) => entry.group(1)!)
          .toList();
      expect(locales, <String>['en', 'zh-Hans']);
    });

    test('both InfoPlist.strings files have exactly the four usage keys', () {
      expect(enStrings.keys.toSet(), usageKeys);
      expect(zhStrings.keys.toSet(), usageKeys);
      expect(enStrings, hasLength(4));
      expect(zhStrings, hasLength(4));
    });

    test('English values equal the Info.plist base values', () {
      final base = <String, String>{};
      for (final match in RegExp(
        r'<key>([A-Za-z]+)</key>\s*<string>([^<]*)</string>',
        dotAll: true,
      ).allMatches(plist)) {
        base[match.group(1)!] = match.group(2)!;
      }
      for (final key in usageKeys) {
        expect(
          base[key],
          isNotNull,
          reason: 'Info.plist is missing $key',
        );
        expect(
          enStrings[key],
          base[key],
          reason: 'en.lproj/$key must match the Info.plist base value',
        );
        expect(
          cjk.hasMatch(base[key]!),
          isFalse,
          reason: 'Info.plist base value for $key must be English',
        );
      }
    });

    test('Chinese values carry the frozen copy and no stray keys', () {
      const bluetooth = 'D3200 Bridge 使用蓝牙查找并管理你的 soundcore Work 设备。';
      final expected = <String, String>{
        'NSBluetoothAlwaysUsageDescription': bluetooth,
        'NSBluetoothPeripheralUsageDescription': bluetooth,
        'NSLocalNetworkUsageDescription': 'D3200 Bridge 会直接连接录音豆的 Wi-Fi 热点以导出录音。',
        'NSMicrophoneUsageDescription': '用于检测虚拟麦克风是否真的在输出声音（readback watchdog）。',
      };
      for (final entry in expected.entries) {
        expect(zhStrings[entry.key], entry.value);
        expect(
          cjk.hasMatch(zhStrings[entry.key]!),
          isTrue,
          reason: 'zh-Hans ${entry.key} must be Chinese',
        );
      }
      // Product identity stays untranslated inside the prompts.
      expect(zhStrings['NSBluetoothAlwaysUsageDescription'], contains('soundcore Work'));
      expect(zhStrings['NSMicrophoneUsageDescription'], contains('readback watchdog'));
    });
  });
}
