import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_locale_binding.dart';
import 'package:anker_recorder/l10n/menu_bar_localization.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The Swift `MenuBarStrings` field order (and therefore the Dart payload key
/// order). Field names are the wire contract between `MenuBarStrings.swift`
/// and `menu_bar_localization.dart`; both sides must change together.
const List<String> _fieldOrder = <String>[
  'stateConnecting',
  'stateTakeUnknown',
  'stateDisconnected',
  'stateConnected',
  'busyPleaseWait',
  'startRecording',
  'pauseRecording',
  'resumeRecording',
  'stopRecording',
  'cancelQueuedStart',
  'disconnectDevice',
  'bindDevice',
  'unbindDevice',
  'connectDevice',
  'connectMenuTitle',
  'connectNamed',
  'boundSuffix',
  'scanNearby',
  'stopScan',
  'showMainWindow',
  'openWorkbench',
  'more',
  'quitApp',
  'audioProfileMenuTitle',
  'soundFieldLabel',
  'profileFar',
  'profileShirt',
  'profileClose',
  'profileOff',
  'stateRowPrefix',
  'deviceRowPrefix',
  'micBatteryPrefix',
  'boxBatteryPrefix',
  'micBatteryShort',
  'boxBatteryShort',
  'batteryReading',
  'batteryChargingSuffix',
  'batteryChargingShort',
  'setDefaultInput',
  'defaultInput',
  'defaultInputIsDefault',
  'defaultInputNotDefault',
  'defaultInputUnknown',
  'rowUnavailableSuffix',
  'recentAlerts',
  'badgeUnread',
  'axDevice',
  'axListSeparator',
  'axError',
  'unbindTitle',
  'unbindBody1',
  'unbindBody2',
  'unbindBody3',
  'unbindBody4',
  'cancel',
  'unbind',
  'micBatteryTooltip',
  'boxBatteryTooltip',
];

/// Swift field name → ARB key; `cancel` reuses `commonCancel`.
const Map<String, String> _arbKeys = <String, String>{
  'stateConnecting': 'menuStateConnecting',
  'stateTakeUnknown': 'menuStateTakeUnknown',
  'stateDisconnected': 'menuStateDisconnected',
  'stateConnected': 'menuStateConnected',
  'busyPleaseWait': 'menuBusyPleaseWait',
  'startRecording': 'menuStartRecording',
  'pauseRecording': 'menuPauseRecording',
  'resumeRecording': 'menuResumeRecording',
  'stopRecording': 'menuStopRecording',
  'cancelQueuedStart': 'menuCancelQueuedStart',
  'disconnectDevice': 'menuDisconnectDevice',
  'bindDevice': 'menuBindDevice',
  'unbindDevice': 'menuUnbindDevice',
  'connectDevice': 'menuConnectDevice',
  'connectMenuTitle': 'menuConnectMenuTitle',
  'connectNamed': 'menuConnectNamed',
  'boundSuffix': 'menuBoundSuffix',
  'scanNearby': 'menuScanNearby',
  'stopScan': 'menuStopScan',
  'showMainWindow': 'menuShowMainWindow',
  'openWorkbench': 'menuOpenWorkbench',
  'more': 'menuMore',
  'quitApp': 'menuQuitApp',
  'audioProfileMenuTitle': 'menuAudioProfileMenuTitle',
  'soundFieldLabel': 'menuSoundFieldLabel',
  'profileFar': 'menuProfileFar',
  'profileShirt': 'menuProfileShirt',
  'profileClose': 'menuProfileClose',
  'profileOff': 'menuProfileOff',
  'stateRowPrefix': 'menuStateRowPrefix',
  'deviceRowPrefix': 'menuDeviceRowPrefix',
  'micBatteryPrefix': 'menuMicBatteryPrefix',
  'boxBatteryPrefix': 'menuBoxBatteryPrefix',
  'micBatteryShort': 'menuMicBatteryShort',
  'boxBatteryShort': 'menuBoxBatteryShort',
  'batteryReading': 'menuBatteryReading',
  'batteryChargingSuffix': 'menuBatteryChargingSuffix',
  'batteryChargingShort': 'menuBatteryChargingShort',
  'setDefaultInput': 'menuSetDefaultInput',
  'defaultInput': 'menuDefaultInput',
  'defaultInputIsDefault': 'menuDefaultInputIsDefault',
  'defaultInputNotDefault': 'menuDefaultInputNotDefault',
  'defaultInputUnknown': 'menuDefaultInputUnknown',
  'rowUnavailableSuffix': 'menuRowUnavailableSuffix',
  'recentAlerts': 'menuRecentAlerts',
  'badgeUnread': 'menuBadgeUnread',
  'axDevice': 'menuAxDevice',
  'axListSeparator': 'menuAxListSeparator',
  'axError': 'menuAxError',
  'unbindTitle': 'menuUnbindTitle',
  'unbindBody1': 'menuUnbindBody1',
  'unbindBody2': 'menuUnbindBody2',
  'unbindBody3': 'menuUnbindBody3',
  'unbindBody4': 'menuUnbindBody4',
  'cancel': 'commonCancel',
  'unbind': 'menuUnbind',
  'micBatteryTooltip': 'menuMicBatteryTooltip',
  'boxBatteryTooltip': 'menuBoxBatteryTooltip',
};

/// Placeholder templates shared with the Swift side (`replacingOccurrences`).
const Map<String, String> _templates = <String, String>{
  'connectNamed': '{name}',
  'boundSuffix': '{name}',
  'stateRowPrefix': '{value}',
  'deviceRowPrefix': '{value}',
  'micBatteryPrefix': '{value}',
  'boxBatteryPrefix': '{value}',
  'micBatteryShort': '{value}',
  'boxBatteryShort': '{value}',
  'axDevice': '{name}',
  'axError': '{text}',
  'micBatteryTooltip': '{value}',
  'boxBatteryTooltip': '{value}',
};

final RegExp _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]');
final RegExp _cjkPunctuation = RegExp(r'[\u3000-\u303f\uff00-\uffef]');
final RegExp _placeholder = RegExp(r'\{([A-Za-z][A-Za-z0-9]*)\}');

String _read(String path) => File(path).readAsStringSync();

/// Parses the literal fields of the built-in `MenuBarStrings.zh` table.
/// The two frozen state labels reference `MenuBarFrozenLabels` constants.
Map<String, String> _parseSwiftZhTable(
  String stringsSource,
  String popoverSource,
) {
  final start = stringsSource.indexOf('static let zh = MenuBarStrings(');
  if (start < 0) fail('MenuBarStrings.swift has no zh table');
  final end = stringsSource.indexOf('\n  )', start);
  if (end < 0) fail('MenuBarStrings.zh is not terminated');
  final block = stringsSource.substring(start, end);
  final values = <String, String>{};
  for (final line in block.split('\n')) {
    final match = RegExp(r'^\s*(\w+):\s*(.+?),?\s*$').firstMatch(line);
    if (match == null) continue;
    final field = match.group(1)!;
    var raw = match.group(2)!.trim();
    if (raw.endsWith(',')) raw = raw.substring(0, raw.length - 1).trim();
    if (raw.startsWith('"') && raw.endsWith('"')) {
      values[field] = raw
          .substring(1, raw.length - 1)
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', '\\');
    } else if (raw.startsWith('MenuBarFrozenLabels.')) {
      final constant = raw.substring('MenuBarFrozenLabels.'.length);
      final pattern = RegExp(
        'static let ${RegExp.escape(constant)} = "([^"]+)"',
      );
      values[field] = pattern.firstMatch(popoverSource)!.group(1)!;
    }
  }
  return values;
}

Map<String, String> _stringsOf(Map<String, Object?> payload) =>
    (payload['strings']! as Map).cast<String, String>();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String> swiftZh;
  late Map<String, String> arbZh;
  late Map<String, String> arbEn;
  late String stringsSource;
  late String nativeSource;

  setUpAll(() {
    stringsSource = _read('macos/Runner/MenuBar/MenuBarStrings.swift');
    final popoverSource = _read('macos/Runner/MenuBar/MenuBarPopover.swift');
    swiftZh = _parseSwiftZhTable(stringsSource, popoverSource);
    final zhRaw =
        jsonDecode(_read('lib/l10n/app_zh.arb')) as Map<String, dynamic>;
    final enRaw =
        jsonDecode(_read('lib/l10n/app_en.arb')) as Map<String, dynamic>;
    arbZh = <String, String>{
      for (final field in _fieldOrder)
        field: zhRaw[_arbKeys[field]!]! as String,
    };
    arbEn = <String, String>{
      for (final field in _fieldOrder)
        field: enRaw[_arbKeys[field]!]! as String,
    };
    nativeSource = _read('macos/Runner/AppDelegate.swift');
  });

  setUp(() {
    resetMenuBarLocalizationPushState();
    AppL10n.apply(const Locale('zh'));
  });

  tearDown(() {
    resetMenuBarLocalizationPushState();
    AppL10n.apply(const Locale('zh'));
  });

  group('payload', () {
    test('has the fixed 58-key table inside strings, for both locales', () {
      for (final (locale, expected) in const <(Locale, String)>[
        (Locale('zh'), 'zh'),
        (Locale('en'), 'en'),
      ]) {
        final payload = MenuBarLocalization.payload(
          lookupAppLocalizations(locale),
        );
        expect(payload.keys.toSet(), {'locale', 'strings'});
        expect(payload['locale'], expected);
        final strings = payload['strings'];
        expect(strings, isA<Map<String, Object?>>());
        final typed = strings! as Map<String, Object?>;
        expect(typed.keys.toList(), _fieldOrder);
        expect(typed, hasLength(58));
        expect(typed.containsKey('locale'), isFalse);
        for (final entry in typed.entries) {
          expect(
            entry.value,
            isA<String>(),
            reason: '${entry.key} must be a final String template',
          );
        }
      }
    });

    test('zh matches the Swift MenuBarStrings.zh table byte-for-byte', () {
      final payload = MenuBarLocalization.payload(
        lookupAppLocalizations(const Locale('zh')),
      );
      final strings = _stringsOf(payload);
      expect(swiftZh, hasLength(58));
      expect(strings.keys.toSet(), swiftZh.keys.toSet());
      for (final field in _fieldOrder) {
        expect(
          strings[field],
          swiftZh[field],
          reason: 'zh payload $field must equal MenuBarStrings.zh.$field',
        );
      }
    });

    test('en matches the English ARB templates and contains no CJK', () {
      final payload = MenuBarLocalization.payload(
        lookupAppLocalizations(const Locale('en')),
      );
      final strings = _stringsOf(payload);
      for (final field in _fieldOrder) {
        final value = strings[field]!;
        expect(
          value,
          arbEn[field],
          reason: 'en payload $field must equal the ARB en template',
        );
        expect(
          _cjk.hasMatch(value),
          isFalse,
          reason: 'en payload $field contains CJK: "$value"',
        );
        expect(
          _cjkPunctuation.hasMatch(value),
          isFalse,
          reason: 'en payload $field contains full-width punctuation',
        );
        expect(
          value.contains("'"),
          isFalse,
          reason: 'en payload $field must use curly apostrophes',
        );
      }
    });

    test('zh and en both keep the 12 template placeholders', () {
      final zhStrings = _stringsOf(
        MenuBarLocalization.payload(lookupAppLocalizations(const Locale('zh'))),
      );
      final enStrings = _stringsOf(
        MenuBarLocalization.payload(lookupAppLocalizations(const Locale('en'))),
      );
      var templated = 0;
      for (final field in _fieldOrder) {
        final zh = zhStrings[field]!;
        final en = enStrings[field]!;
        final zhNames = _placeholder
            .allMatches(zh)
            .map((match) => match.group(1)!)
            .toSet();
        final enNames = _placeholder
            .allMatches(en)
            .map((match) => match.group(1)!)
            .toSet();
        expect(enNames, zhNames, reason: 'placeholder parity for $field');
        if (zhNames.isNotEmpty) templated++;
        final expectedPlaceholder = _templates[field];
        if (expectedPlaceholder != null) {
          expect(
            zh,
            contains(expectedPlaceholder),
            reason: 'zh $field must keep $expectedPlaceholder',
          );
          expect(
            en,
            contains(expectedPlaceholder),
            reason: 'en $field must keep $expectedPlaceholder',
          );
        } else {
          expect(zhNames, isEmpty, reason: '$field is not a template');
        }
      }
      expect(templated, _templates.length);
      expect(_templates, hasLength(12));
      // ARB and Swift default table agree on the same template strings.
      for (final field in _fieldOrder) {
        expect(zhStrings[field], arbZh[field]);
      }
    });

    test(
      'locale is chosen from the passed localizations, not global state',
      () {
        AppL10n.apply(const Locale('zh'));

        final enPayload = MenuBarLocalization.payload(
          lookupAppLocalizations(const Locale('en')),
        );
        expect(enPayload['locale'], 'en');
        expect(_stringsOf(enPayload)['startRecording'], 'Start recording');

        AppL10n.apply(const Locale('en'));
        final zhPayload = MenuBarLocalization.payload(
          lookupAppLocalizations(const Locale('zh')),
        );
        expect(zhPayload['locale'], 'zh');
        expect(_stringsOf(zhPayload)['startRecording'], '开始录音');
      },
    );

    test('key order and field names match the Swift MenuBarStrings struct', () {
      final fields = RegExp(
        r'^\s*var (\w+): String$',
        multiLine: true,
      ).allMatches(stringsSource).map((match) => match.group(1)!).toList();
      expect(fields, _fieldOrder);
      expect(swiftZh.keys.toList(), _fieldOrder);
      expect(_arbKeys.keys.toList(), _fieldOrder);
    });

    test('method name and channel match the native handler', () {
      expect(MenuBarLocalization.method, 'updateLocalization');
      expect(nativeSource, contains('name: "soundcore/menubar"'));
      expect(nativeSource, contains('call.method == "updateLocalization"'));
      expect(nativeSource, contains('func handleLocalizationCall('));
      expect(nativeSource, contains('locale == "zh" || locale == "en"'));
      expect(nativeSource, contains('payload["strings"] is [String: Any]'));

      final source = _read('lib/l10n/menu_bar_localization.dart');
      expect(source, contains("MethodChannel('soundcore/menubar')"));
      expect(source, contains('MenuBarLocalization.method,'));
      expect(source, contains('MenuBarLocalization.payload(l10n),'));
    });
  });

  group('pushMenuBarLocalization', () {
    const channel = MethodChannel('soundcore/menubar');

    void mockChannel(Future<Object?> Function(MethodCall call) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, handler);
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
    }

    test('pushes updateLocalization once per language', () async {
      final calls = <MethodCall>[];
      mockChannel((call) async {
        calls.add(call);
        return null;
      });

      await pushMenuBarLocalization();
      expect(calls, hasLength(1));
      expect(calls.single.method, 'updateLocalization');
      final payload = (calls.single.arguments as Map).cast<String, Object?>();
      expect(payload.keys.toSet(), {'locale', 'strings'});
      expect(payload['locale'], 'zh');
      final strings = payload['strings']! as Map<Object?, Object?>;
      expect(strings.keys.toList(), _fieldOrder);
      expect(strings, hasLength(58));

      // Repeating the same language is a no-op.
      await pushMenuBarLocalization();
      expect(calls, hasLength(1));

      AppL10n.apply(const Locale('en'));
      await pushMenuBarLocalization();
      expect(calls, hasLength(2));
      final enPayload = (calls.last.arguments as Map).cast<String, Object?>();
      expect(enPayload['locale'], 'en');
      expect(
        enPayload['strings'],
        equals(MenuBarLocalization.payload(AppL10n.current)['strings']),
      );

      await pushMenuBarLocalization();
      expect(calls, hasLength(2), reason: 'same language must not push twice');
    });

    test(
      'the awaited bootstrap makes the first push carry persisted en',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'anker_menu_bar_l10n_boot_',
        );
        final previousOverride = AppSettingsStore.debugFileOverride;
        addTearDown(() async {
          AppSettingsStore.debugFileOverride = previousOverride;
          await AppSettingsStore.debugDrainPendingWrites();
          if (await directory.exists()) {
            await directory.delete(recursive: true);
          }
        });
        final file = File('${directory.path}/app_settings.json');
        await file.writeAsString(
          jsonEncode(const <String, Object?>{'appLocale': 'en'}),
        );
        AppSettingsStore.debugFileOverride = file;

        final calls = <MethodCall>[];
        mockChannel((call) async {
          calls.add(call);
          return null;
        });

        // Mirrors the macOS startup block: the bootstrap started earlier is
        // awaited before the first localization push.
        final bootstrap = bootstrapAppL10n(
          loadPreference: () async => (await AppSettingsStore.load()).appLocale,
        );
        await bootstrap;
        await pushMenuBarLocalization();

        expect(
          calls,
          hasLength(1),
          reason: 'the default zh table must not be pushed first',
        );
        final payload = (calls.single.arguments as Map).cast<String, Object?>();
        expect(payload['locale'], 'en');
        final strings = payload['strings']! as Map<Object?, Object?>;
        expect(strings['stateDisconnected'], 'Not connected');
        expect(strings.containsKey('locale'), isFalse);
      },
    );

    test('the awaited bootstrap makes the first push carry the English system locale', () async {
      final directory = await Directory.systemTemp.createTemp(
        'anker_menu_bar_l10n_system_',
      );
      final previousFileOverride = AppSettingsStore.debugFileOverride;
      final previousLocales = AppLocaleResolver.debugSystemLocalesOverride;
      addTearDown(() async {
        AppSettingsStore.debugFileOverride = previousFileOverride;
        AppLocaleResolver.debugSystemLocalesOverride = previousLocales;
        await AppSettingsStore.debugDrainPendingWrites();
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      AppSettingsStore.debugFileOverride = File(
        '${directory.path}/missing.json',
      );
      AppLocaleResolver.debugSystemLocalesOverride = const <Locale>[
        Locale('en', 'US'),
      ];

      final calls = <MethodCall>[];
      mockChannel((call) async {
        calls.add(call);
        return null;
      });

      final bootstrap = bootstrapAppL10n(
        loadPreference: () async => (await AppSettingsStore.load()).appLocale,
      );
      await bootstrap;
      await pushMenuBarLocalization();

      expect(
        calls,
        hasLength(1),
        reason: 'the default zh table must not be pushed first',
      );
      final payload = (calls.single.arguments as Map).cast<String, Object?>();
      expect(payload['locale'], 'en');
      final strings = payload['strings']! as Map<Object?, Object?>;
      expect(strings['stateDisconnected'], 'Not connected');
    });

    test('a missing plugin is swallowed, logged and retried later', () async {
      final logs = <String?>[];
      var calls = 0;
      mockChannel((call) async {
        calls++;
        throw MissingPluginException();
      });
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        logs.add(message);
      };
      try {
        await expectLater(pushMenuBarLocalization(), completes);
      } finally {
        debugPrint = previousDebugPrint;
      }
      expect(calls, 1);
      expect(logs, hasLength(1));
      expect(logs.single, startsWith('[MenuBar] localization push failed:'));
      expect(logs.single, contains('MissingPluginException'));

      // A failed push releases the remembered locale, so a retry sends again.
      mockChannel((call) async {
        calls++;
        return null;
      });
      await pushMenuBarLocalization();
      expect(calls, 2);
      await pushMenuBarLocalization();
      expect(calls, 2);
    });

    test('a platform error is swallowed and can be retried', () async {
      var calls = 0;
      mockChannel((call) async {
        calls++;
        throw PlatformException(code: 'boom', message: 'failed');
      });
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {};
      try {
        await expectLater(pushMenuBarLocalization(), completes);
      } finally {
        debugPrint = previousDebugPrint;
      }
      expect(calls, 1);

      mockChannel((call) async {
        calls++;
        return null;
      });
      await pushMenuBarLocalization();
      expect(calls, 2);
    });
  });
}
