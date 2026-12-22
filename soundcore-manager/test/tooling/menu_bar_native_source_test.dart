import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source-level contract test for the native menu bar (spec :213-216).
///
/// The real AppKit behavior cannot be exercised locally (no app build, no
/// BLE, no NSStatusItem click), so this pins the *shape* of
/// `macos/Runner/AppDelegate.swift` to the frozen contract and keeps it in
/// sync with the Dart snapshot payload. It is a supplement to
/// `swiftc -parse`, never a replacement: it cannot prove the Swift compiles.
void main() {
  final native = File('macos/Runner/AppDelegate.swift').readAsStringSync();
  final windowSource = File('macos/Runner/MainFlutterWindow.swift')
      .readAsStringSync();
  final snapshotDart = File('lib/state/menu_bar_snapshot.dart')
      .readAsStringSync();
  final mainDart = File('lib/main.dart').readAsStringSync();
  final startupDart = File('lib/platform/startup_timeline.dart')
      .readAsStringSync();
  final menuBarStrings = File('macos/Runner/MenuBar/MenuBarStrings.swift')
      .readAsStringSync();
  final popoverSource = File('macos/Runner/MenuBar/MenuBarPopover.swift')
      .readAsStringSync();
  final mainMenuStrings = File(
    'macos/Runner/zh-Hans.lproj/MainMenu.strings',
  ).readAsStringSync();
  final localizationDart = File('lib/l10n/menu_bar_localization.dart')
      .readAsStringSync();
  final arbZh =
      jsonDecode(File('lib/l10n/app_zh.arb').readAsStringSync())
          as Map<String, dynamic>;
  final arbEn =
      jsonDecode(File('lib/l10n/app_en.arb').readAsStringSync())
          as Map<String, dynamic>;

  // Called from `main()` before any test starts, so it cannot use `expect`.
  String slice(String source, String start, String end) {
    final from = source.indexOf(start);
    if (from < 0) {
      throw StateError('missing anchor: $start');
    }
    final to = source.indexOf(end, from + start.length);
    if (to < 0) {
      throw StateError('missing end anchor: $end');
    }
    return source.substring(from, to);
  }

  List<String> quotedKeys(String source) =>
      RegExp(r"'([A-Za-z][A-Za-z0-9]*)':")
          .allMatches(source)
          .map((m) => m.group(1)!)
          .toList();

  String renderBodyOf(String source) =>
      slice(source, 'private func render()', 'private func connectBoundDevice');

  /// Parses the literal fields of the built-in `MenuBarStrings.zh` table.
  /// The two frozen state labels reference `MenuBarFrozenLabels` constants,
  /// which keep their single owner in `MenuBarPopover.swift`.
  Map<String, String> parseSwiftZhTable() {
    final start = menuBarStrings.indexOf('static let zh = MenuBarStrings(');
    if (start < 0) throw StateError('MenuBarStrings.swift has no zh table');
    final end = menuBarStrings.indexOf('\n  )', start);
    if (end < 0) throw StateError('MenuBarStrings.zh is not terminated');
    final block = menuBarStrings.substring(start, end);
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

  /// Parses a `.strings` file into its raw key → value map.
  Map<String, String> parseStringsFile(String source) {
    final entries = <String, String>{};
    final pattern = RegExp(r'"([^"]+)"\s*=\s*"((?:[^"\\]|\\.)*)";');
    for (final match in pattern.allMatches(source)) {
      entries[match.group(1)!] = match
          .group(2)!
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', '\\');
    }
    return entries;
  }

  final zhStrings = parseSwiftZhTable();
  final mainMenuEntries = parseStringsFile(mainMenuStrings);

  final setupBody = slice(
    native,
    'private func setupStatusItem()',
    'private func makeAudioProfileMenu()',
  );

  group('snapshot payload alignment', () {
    test('native SnapshotKey literals cover exactly the Dart JSON keys', () {
      final swiftBlock = slice(native, 'private enum SnapshotKey {', '\n  }\n');
      final swiftKeys = RegExp(r'static let \w+ = "([^"]+)"')
          .allMatches(swiftBlock)
          .map((m) => m.group(1)!)
          .toList();

      final deviceJson = slice(
        snapshotDart,
        'class MenuBarDevice {',
        'class MenuBarSnapshot {',
      );
      final snapshotJson = slice(
        snapshotDart,
        'class MenuBarSnapshot {',
        'static MenuBarSnapshot fromController',
      );
      final deviceKeys = quotedKeys(deviceJson);
      final snapshotKeys = quotedKeys(snapshotJson);

      expect(deviceKeys, hasLength(4), reason: 'MenuBarDevice.toJson keys');
      expect(
        snapshotKeys,
        hasLength(25),
        reason: 'MenuBarSnapshot.toJson keys',
      );
      expect(swiftKeys.toSet(), {
        ...snapshotKeys,
        ...deviceKeys,
      }, reason: 'AppDelegate SnapshotKey must match menu_bar_snapshot toJson');
      expect(swiftKeys, hasLength(29));
    });

    test('home disclosure adds no native notice surface or snapshot key', () {
      // The one-time disclosure is Home-only. Neither the legacy status menu
      // nor the popover payload may learn about it (the frozen 25-key/29-literal
      // contract above stays the single source of truth).
      final popover = File('macos/Runner/MenuBar/MenuBarPopover.swift')
          .readAsStringSync();
      for (final source in [native, popover]) {
        expect(source, isNot(contains('autoDeleteNotice')));
        expect(source.toLowerCase(), isNot(contains('noticeseen')));
      }

      // Popover row order is still driven by the existing row ids.
      expect(popover, contains('enum MenuBarTransportRowID'));
      expect(popover, contains('transportRowIDs'));
    });

    test(
      'updateSnapshot is parsed tolerantly on the soundcore/menubar channel',
      () {
        expect(native, contains('name: "soundcore/menubar"'));
        expect(native, contains('call.method == "updateSnapshot"'));
        // Non-dictionary payloads are ignored as a whole instead of crashing.
        expect(native, contains('call.arguments as? [String: Any]'));
        expect(native, contains('applySnapshot(snapshot)'));
        // Existing channel behavior is preserved.
        expect(native, contains('call.method == "updateAudioProfileMenu"'));
        expect(native, contains('FlutterMethodNotImplemented'));
      },
    );
  });

  group('native -> Dart actions', () {
    test('the seven new methods are invoked by their exact names', () {
      for (final method in <String>[
        'resumeRecording',
        'disconnectDevice',
        'startScan',
        'stopScan',
        'bindDevice',
      ]) {
        expect(
          native,
          contains('invoke("$method")'),
          reason: 'missing menu action $method',
        );
      }
      // connectDevice carries the selected device id; unbind is the
      // confirmation-gated one.
      expect(native, contains('invoke("connectDevice", arguments: id)'));
      expect(native, contains('invoke("unbindDevice")'));
      expect(
        native,
        contains('guard let id = sender.representedObject as? String'),
      );
    });

    test('pre-existing recording/profile/termination methods are kept', () {
      expect(native, contains('channel.invokeMethod("startRecording"'));
      expect(native, contains('channel.invokeMethod("pauseRecording"'));
      expect(native, contains('channel.invokeMethod("stopRecording"'));
      expect(native, contains('invokeMethod("setAudioProfile"'));
      expect(native, contains('channel.invokeMethod("prepareForTermination"'));
    });

    test('no native or Dart ⌘F forwarding', () {
      // ⌘F used to be rebound from the xib's Find… item to a Dart search-focus
      // channel, with a retrying install to survive the late main-menu attach.
      // The shortcut was removed outright: the native rebind, its retry state
      // and the Dart channel method must not come back.
      for (final needle in const <String>[
        'installFindMenuItem',
        'scheduleFindMenuItemInstall',
        'findMenuRetryTimer',
        'focusLibrarySearch',
      ]) {
        expect(
          native,
          isNot(contains(needle)),
          reason: 'native still carries $needle',
        );
        expect(
          mainDart,
          isNot(contains(needle)),
          reason: 'Dart still carries $needle',
        );
      }
      expect(
        File('lib/platform/library_search_focus.dart').existsSync(),
        isFalse,
        reason: 'LibrarySearchFocus only ever served ⌘F',
      );
    });

    test('Dart and native agree on the channel name and all menu methods', () {
      expect(mainDart, contains("'soundcore/menubar'"));
      expect(localizationDart, contains("'soundcore/menubar'"));
      for (final method in <String>[
        'updateSnapshot',
        'resumeRecording',
        'disconnectDevice',
        'connectDevice',
        'startScan',
        'stopScan',
        'bindDevice',
        'unbindDevice',
        'updateLocalization',
      ]) {
        expect(native, contains('"$method"'), reason: 'native lacks $method');
        // `updateLocalization` is owned by the localization helper; the menu
        // command surface stays in main.dart.
        final dartSource = method == 'updateLocalization'
            ? localizationDart
            : mainDart;
        expect(dartSource, contains("'$method'"), reason: 'Dart lacks $method');
      }
      expect(
        localizationDart,
        contains("static const String method = 'updateLocalization';"),
      );
      // ⌘F was the only menu command with no counterpart on one side; the
      // channel itself stays.
      expect(mainDart, isNot(contains('focusLibrarySearch')));
    });
  });

  group('menu structure', () {
    test('items are added in the frozen spec order with autoenables off', () {
      expect(native, contains('menu.autoenablesItems = false'));
      expect(native, contains('submenu.autoenablesItems = false'));
      // Must be set before items are added, otherwise AppKit overrides
      // every custom isEnabled.
      expect(
        setupBody.indexOf('menu.autoenablesItems = false'),
        lessThan(setupBody.indexOf('menu.addItem(')),
      );

      final added = setupBody
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.startsWith('menu.addItem('))
          .map(
            (line) => line.substring('menu.addItem('.length, line.length - 1),
          )
          .toList();
      expect(added, <String>[
        'statusRow',
        'statusDetailRow',
        'errorRow',
        'deviceRow',
        'micBatteryRow',
        'boxBatteryRow',
        '.separator()',
        'connectRoot',
        'disconnectItem',
        'bindItem',
        'unbindItem',
        '.separator()',
        'startItem',
        'pauseItem',
        'resumeItem',
        'stopItem',
        '.separator()',
        'makeAudioProfileMenu()',
        '.separator()',
        'showWindowItem',
        'quitItem',
      ]);
    });

    test(
      'pre-snapshot state uses the default disconnected copy and disables '
      'all recording items',
      () {
        // The zh copy lives in `MenuBarStrings.zh`; `setupStatusItem` reads
        // the active table through `strings.<field>`.
        expect(zhStrings['stateRowPrefix'], '状态：{value}');
        expect(zhStrings['stateDisconnected'], '未连接');
        expect(
          setupBody,
          contains(
            'makeDisabledItem(strings.stateRowPrefix.replacingOccurrences(of: "{value}", with: strings.stateDisconnected))',
          ),
        );
        expect(setupBody, contains('applyStaticTitles()'));
        expect(setupBody, contains('renderedKey = ""'));
        expect(setupBody, contains('render()'));
        for (final item in <String>[
          'startItem',
          'pauseItem',
          'resumeItem',
          'stopItem',
        ]) {
          expect(
            setupBody,
            contains('$item.isEnabled = false'),
            reason: '$item must start disabled until the first snapshot',
          );
        }
        for (final (field, zh) in const [
          ('startRecording', '开始录音'),
          ('pauseRecording', '暂停录音'),
          ('resumeRecording', '继续录音'),
          ('stopRecording', '结束录音'),
          ('showMainWindow', '显示主窗口'),
          ('quitApp', '退出 D3200 Bridge'),
        ]) {
          expect(zhStrings[field], zh);
          expect(setupBody, contains('makeItem(strings.$field,'));
        }
      },
    );

    test(
      'connection area uses one submenu and eight fixed candidate slots',
      () {
        final connectBody = slice(
          native,
          'private func makeConnectMenu()',
          '// MARK: - Snapshot parsing',
        );
        expect(connectBody, contains('for _ in 0..<8'));
        expect(connectBody, contains('candidateSlots = slots'));
        expect(zhStrings['scanNearby'], '扫描附近设备');
        expect(zhStrings['stopScan'], '停止扫描');
        expect(connectBody, contains('makeItem(strings.scanNearby,'));
        expect(connectBody, contains('makeItem(strings.stopScan,'));
        expect(connectBody, contains('scan.isEnabled = false'));
        expect(connectBody, contains('stop.isEnabled = false'));
        // Candidate titles mark the bound device without rebuilding the menu.
        expect(zhStrings['boundSuffix'], '{name} 已绑定');
        expect(
          native,
          contains(
            'slot.title = isBound ? strings.boundSuffix.replacingOccurrences(of: "{name}", with: name) : name',
          ),
        );
        expect(native, contains('connectRoot?.isHidden = connected'));
        expect(
          native,
          contains('disconnectItem?.isEnabled = connected && canDisconnect'),
        );
      },
    );

    test('every can* flag drives exactly its own menu item', () {
      // `swiftc -parse` cannot catch a swapped binding (pauseItem ← canResume),
      // so pin each mapping to its literal assignment inside `render()`.
      final renderBody = slice(
        native,
        'private func render()',
        'private func connectBoundDevice',
      );
      const wiring = <String, String>{
        'startItem?.isEnabled': 'canStart',
        'pauseItem?.isEnabled': 'canPause',
        'resumeItem?.isEnabled': 'canResume',
        'stopItem?.isEnabled': 'canStop',
        'disconnectItem?.isEnabled': 'connected && canDisconnect',
        'scanItem?.isEnabled': 'canScan',
        'stopScanItem?.isEnabled': 'canStopScan',
        'bindItem?.isEnabled': 'showBind && canBind',
        'unbindItem?.isEnabled':
            'showUnbind && canUnbind && !unbindAlertVisible',
      };
      wiring.forEach((item, flag) {
        expect(
          renderBody,
          contains('$item = $flag'),
          reason: '$item must be driven by $flag',
        );
        // Exactly one assignment each: a duplicate or swapped mapping fails.
        // Anchor at line start so `scanItem` does not match inside
        // `stopScanItem` (and `bindItem` inside `unbindItem`).
        expect(
          RegExp(
            '^\\s*${RegExp.escape(item)}',
            multiLine: true,
          ).allMatches(renderBody).length,
          1,
          reason: '$item must be assigned once inside render()',
        );
      });
    });

    test('status detail, error row and offline bound entry are rendered', () {
      final renderBody = slice(
        native,
        'private func render()',
        'private func connectBoundDevice',
      );
      // Status line, optional detail line and the ⚠ error line (spec :212-213).
      expect(zhStrings['stateRowPrefix'], '状态：{value}');
      expect(zhStrings['stateDisconnected'], '未连接');
      expect(
        renderBody,
        contains(
          'statusRow?.title = strings.stateRowPrefix.replacingOccurrences(of: "{value}", with: stateLabel)',
        ),
      );
      expect(
        renderBody,
        contains(
          'let stateLabel = storedString(SnapshotKey.stateLabel) ?? strings.stateDisconnected',
        ),
      );
      expect(renderBody, contains('statusDetailRow?.title = statusText'));
      expect(renderBody, contains('statusDetailRow?.isHidden = false'));
      expect(renderBody, contains('statusDetailRow?.isHidden = true'));
      expect(renderBody, contains('errorRow?.title = "⚠ " + errorText'));
      expect(renderBody, contains('errorRow?.isHidden = false'));

      // Bound-but-offline entry "连接 <deviceName>" (spec :220). Dart resolves
      // the persisted device; the menu never guesses an id from candidates.
      // The fallback is hidden when the same bound device already
      // advertises as a candidate, so one device never yields two rows.
      expect(renderBody, contains('let hasBoundCandidate = devices.contains'));
      expect(
        renderBody,
        contains('(entry[SnapshotKey.boundAdvertised] as? Bool) == true'),
      );
      expect(renderBody, contains('let connectAllowed = !busy && !recording'));
      expect(
        renderBody,
        contains(
          'let offlineName = (bound && !connected && !hasBoundCandidate) ? deviceName : ""',
        ),
      );
      expect(zhStrings['connectMenuTitle'], '连接');
      expect(zhStrings['connectNamed'], '连接 {name}');
      expect(
        renderBody,
        contains('connectOfflineItem?.title = strings.connectMenuTitle'),
      );
      expect(
        renderBody,
        contains(
          'connectOfflineItem?.title = strings.connectNamed.replacingOccurrences(of: "{name}", with: offlineName)',
        ),
      );
      expect(
        renderBody,
        contains('connectOfflineItem?.representedObject = nil'),
      );
      expect(
        renderBody,
        contains('connectOfflineItem?.isEnabled = connectAllowed'),
      );
      expect(renderBody, isNot(contains('offlineDeviceId(')));

      // Candidate slots are disabled while busy/recording; a paused take only
      // allows re-selecting the already-bound device.
      expect(
        renderBody,
        contains(
          'slot.isEnabled = id != nil && !busy && !recording && (!paused || isBound)',
        ),
      );
      expect(
        renderBody,
        contains('busy ? "busy1" : "busy0"'),
        reason: 'busy must enter renderedKey',
      );
      expect(renderBody, contains('recording ? "r1" : "r0"'));
      expect(renderBody, contains('paused ? "p1" : "p0"'));

      final actionBody = slice(
        native,
        'private func connectBoundDevice',
        '@objc private func showMainWindow()',
      );
      expect(actionBody, contains('invoke("connectBoundDevice")'));
    });

    test('battery rows and status item title follow the battery contract', () {
      expect(zhStrings['micBatteryPrefix'], '麦克风电量：{value}');
      expect(zhStrings['boxBatteryPrefix'], '充电盒电量：{value}');
      expect(zhStrings['batteryReading'], '读取中…');
      expect(zhStrings['batteryChargingSuffix'], '（充电中）');
      expect(zhStrings['micBatteryTooltip'], '麦克风电量 {value}');
      expect(zhStrings['boxBatteryTooltip'], '充电盒电量 {value}');
      expect(
        native,
        contains(
          r'micBatteryRow?.title = strings.micBatteryPrefix.replacingOccurrences(of: "{value}", with: "\(mic)%" + (micCharging ? strings.batteryChargingSuffix : ""))',
        ),
      );
      expect(
        native,
        contains(
          'micBatteryRow?.title = strings.micBatteryPrefix.replacingOccurrences(of: "{value}", with: strings.batteryReading)',
        ),
      );
      expect(
        native,
        contains(
          r'boxBatteryRow?.title = strings.boxBatteryPrefix.replacingOccurrences(of: "{value}", with: "\(box)%" + (boxCharging ? strings.batteryChargingSuffix : ""))',
        ),
      );
      expect(native, contains('boxBatteryRow?.isHidden = true'));
      // Fixed-width monospaced font plus "%3d%%" keeps the text from
      // shifting the status item; the icon must stay visible beside it.
      expect(
        native,
        contains(
          'button.font = NSFont.monospacedSystemFont(ofSize: 0, weight: .regular)',
        ),
      );
      expect(native, contains('button.imagePosition = .imageLeading'));
      expect(
        native,
        contains(
          r'let batterySuffix = (connected && micBattery != nil) ? String(format: " %3d%%", micBattery ?? 0) : ""',
        ),
      );
      expect(
        native,
        contains(
          'button.title = ((button.image == nil) ? "SC" : "") + batterySuffix',
        ),
      );
      expect(
        native,
        contains('let toolTip = toolTipParts.joined(separator: " · ")'),
      );
      expect(
        native,
        contains('button.toolTip = toolTip.isEmpty ? nil : toolTip'),
      );
      expect(
        native,
        contains(
          r'toolTipParts.append(strings.micBatteryTooltip.replacingOccurrences(of: "{value}", with: "\(mic)%" + (micCharging ? strings.batteryChargingSuffix : "")))',
        ),
      );
      expect(
        native,
        contains(
          r'toolTipParts.append(strings.boxBatteryTooltip.replacingOccurrences(of: "{value}", with: "\(box)%" + (boxCharging ? strings.batteryChargingSuffix : "")))',
        ),
      );
      expect(
        renderBodyOf(native),
        contains('toolTipParts.append("⚠ " + errorText)'),
        reason: 'the error must be reachable from the tooltip/help text',
      );
    });

    test('status item switches symbol, disabled look and accessibility', () {
      final renderBody = renderBodyOf(native);
      final symbolBody = slice(
        native,
        'private static func statusSymbolName(',
        '// MARK: - Rendering',
      );
      for (final symbol in const [
        'record.circle.fill',
        'pause.circle.fill',
        'antenna.radiowaves.left.and.right',
        'exclamationmark.triangle',
        'waveform',
      ]) {
        expect(
          symbolBody,
          contains('"$symbol"'),
          reason: 'missing status symbol $symbol',
        );
      }
      // These labels have exactly one owner in the native source set; a
      // mismatch silently freezes the icon on the previous state. The table
      // helper matches against both the current and the previous table so a
      // snapshot and a localization push crossing in flight never misclassify
      // the connecting/unknown states.
      expect(
        renderBody,
        contains(
          'connecting: MenuBarFrozenLabels.isConnecting(stateLabel, current: strings, previous: previousStrings)',
        ),
      );
      expect(
        renderBody,
        contains(
          'takeStateUnknown: MenuBarFrozenLabels.isTakeStateUnknown(stateLabel, current: strings, previous: previousStrings)',
        ),
      );
      expect(popoverSource, contains('static func isConnecting('));
      expect(popoverSource, contains('current: MenuBarStrings'));
      expect(popoverSource, contains('previous: MenuBarStrings'));
      expect(popoverSource, contains('static func isTakeStateUnknown('));
      // The default zh table resolves the two frozen labels from their single
      // owner instead of duplicating the literals.
      expect(
        menuBarStrings,
        contains('stateConnecting: MenuBarFrozenLabels.connecting,'),
      );
      expect(
        menuBarStrings,
        contains('stateTakeUnknown: MenuBarFrozenLabels.takeStateUnknown,'),
      );
      expect(zhStrings['stateConnecting'], '正在连接…');
      expect(zhStrings['stateTakeUnknown'], '录音状态待确认');
      expect(renderBody, contains('button.appearsDisabled = !connected'));
      expect(
        renderBody,
        contains('button.setAccessibilityLabel("soundcore Work")'),
      );
      expect(renderBody, contains('button.setAccessibilityValue(stateLabel)'));
      expect(renderBody, contains('button.setAccessibilityHelp(toolTip)'));
    });
  });

  group('main menu localization', () {
    final xib = File('macos/Runner/Base.lproj/MainMenu.xib').readAsStringSync();

    List<String> itemTitles(String menuSource) {
      final titles = <String>[];
      for (final block in menuSource.split('<menuItem').skip(1)) {
        if (block.contains('isSeparatorItem="YES"')) {
          titles.add('---');
          continue;
        }
        final title = RegExp(r'title="([^"]*)"').firstMatch(block);
        if (title != null) titles.add(title.group(1)!);
      }
      return titles;
    }

    String? itemBlock(String title) {
      final start = xib.indexOf('<menuItem title="$title"');
      if (start < 0) return null;
      final end = xib.indexOf('</menuItem>', start);
      if (end < 0) return null;
      return xib.substring(start, end);
    }

    test(
      'every Base title is English and the product name is spelled out',
      () {
        final titles = RegExp(r'<(?:menuItem|menu)\b[^>]*\btitle="([^"]*)"')
            .allMatches(xib)
            .map((match) => match.group(1)!)
            .toSet();
        expect(titles, isNotEmpty);
        // The root menu title never appears in the menu bar. The product name
        // is not translated; AppKit never substitutes the old placeholder, so
        // it has to be the real name.
        titles.remove('Main Menu');
        expect(
          titles,
          containsAll(<String>[
            'D3200 Bridge',
            'About D3200 Bridge',
            'Hide D3200 Bridge',
            'Quit D3200 Bridge',
          ]),
        );
        expect(
          xib,
          isNot(contains('APP_NAME')),
          reason: 'every placeholder must be replaced with the product name',
        );
        // Base.lproj is the English source of truth: unsupported system
        // languages fall back to English, so no Base title may be Chinese.
        for (final title in titles) {
          expect(
            RegExp(
              r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]',
            ).hasMatch(title),
            isFalse,
            reason: 'Base menu title "$title" must not contain CJK',
          );
          expect(
            RegExp(r'[\u3000-\u303f\uff00-\uffef]').hasMatch(title),
            isFalse,
            reason: 'Base menu title "$title" must use ASCII punctuation',
          );
        }
        expect(
          titles,
          containsAll(<String>[
            'D3200 Bridge',
            'About D3200 Bridge',
            'Hide D3200 Bridge',
            'Quit D3200 Bridge',
            'Edit',
            'View',
            'Window',
            'Help',
            'Undo',
            'Redo',
            'Cut',
            'Copy',
            'Paste',
            'Paste and Match Style',
            'Delete',
            'Select All',
            'Find',
            'Spelling and Grammar',
            'Substitutions',
            'Transformations',
            'Speech',
            'Find and Replace…',
            'Find Next',
            'Find Previous',
            'Use Selection for Find',
            'Jump to Selection',
            'Show Spelling and Grammar',
            'Check Document Now',
            'Check Spelling While Typing',
            'Check Grammar With Spelling',
            'Correct Spelling Automatically',
            'Show Substitutions',
            'Smart Copy/Paste',
            'Smart Quotes',
            'Smart Dashes',
            'Smart Links',
            'Data Detectors',
            'Text Replacement',
            'Make Upper Case',
            'Make Lower Case',
            'Capitalize',
            'Start Speaking',
            'Stop Speaking',
            'Enter Full Screen',
            'Close',
            'Minimize',
            'Zoom',
            'Bring All to Front',
          ]),
        );
        // The Chinese titles moved verbatim into the zh-Hans strings table,
        // keyed by the xib ObjectIDs.
        expect(mainMenuEntries, hasLength(64));
        for (final zh in const <String>[
          '编辑',
          '显示',
          '窗口',
          '帮助',
          '撤销',
          '重做',
          '剪切',
          '拷贝',
          '粘贴',
          '粘贴并匹配样式',
          '删除',
          '全选',
          '查找',
          '拼写和语法',
          '替换',
          '变换',
          '语音',
          '查找并替换…',
          '查找下一个',
          '查找上一个',
          '使用所选内容查找',
          '跳到所选内容',
          '显示拼写和语法',
          '立即检查文稿',
          '键入时检查拼写',
          '检查拼写和语法',
          '自动纠正拼写',
          '显示替换',
          '智能拷贝/粘贴',
          '智能引号',
          '智能破折号',
          '智能链接',
          '数据检测器',
          '文本替换',
          '转换为大写',
          '转换为小写',
          '首字母大写',
          '开始朗读',
          '停止朗读',
          '进入全屏',
          '关闭窗口',
          '最小化',
          '缩放',
          '全部置于顶层',
        ]) {
          expect(
            mainMenuEntries.values,
            contains(zh),
            reason: 'zh-Hans MainMenu.strings lost "$zh"',
          );
        }
        for (final (id, zh) in const <(String, String)>[
          ('AYu-sK-qS6', 'Main Menu'),
          ('1Xt-HY-uBw', 'D3200 Bridge'),
          ('uQy-DD-JDr', 'D3200 Bridge'),
          ('5kV-Vb-QxS', '关于 D3200 Bridge'),
          ('NMo-om-nkz', '服务'),
          ('Olw-nP-bQN', '隐藏 D3200 Bridge'),
          ('Vdr-fp-XzO', '隐藏其他'),
          ('Kd2-mp-pUS', '全部显示'),
          ('4sb-4s-VLi', '退出 D3200 Bridge'),
          ('5QF-Oa-p0T', '编辑'),
          ('H8h-7b-M4v', '显示'),
          ('Td7-aD-5lo', '窗口'),
          ('W22-Cl-001', '关闭窗口'),
          ('EPT-qC-fAb', '帮助'),
          ('QvC-M9-y7g', 'D3200 Bridge'),
        ]) {
          expect(
            mainMenuEntries['$id.title'],
            zh,
            reason: 'zh-Hans ObjectID mapping for $id',
          );
        }
        expect(xib, isNot(contains('关于 D3200 Bridge')));
        expect(mainMenuStrings, isNot(contains('Preferences')));
      },
    );

    test(
      'the app menu drops the dead Preferences entry and keeps its order',
      () {
        final appleStart = xib.indexOf('systemMenu="apple"');
        expect(appleStart, greaterThanOrEqualTo(0));
        final appleEnd = xib.indexOf('</menu>', appleStart);
        expect(appleEnd, greaterThan(appleStart));
        final apple = xib.substring(appleStart, appleEnd);
        expect(itemTitles(apple), <String>[
          'About D3200 Bridge',
          '---',
          'Services',
          '---',
          'Hide D3200 Bridge',
          'Hide Others',
          'Show All',
          '---',
          'Quit D3200 Bridge',
        ]);
        // The same app menu in Chinese, keyed by the frozen xib ObjectIDs.
        for (final (id, zh) in const <(String, String)>[
          ('5kV-Vb-QxS', '关于 D3200 Bridge'),
          ('NMo-om-nkz', '服务'),
          ('Olw-nP-bQN', '隐藏 D3200 Bridge'),
          ('Vdr-fp-XzO', '隐藏其他'),
          ('Kd2-mp-pUS', '全部显示'),
          ('4sb-4s-VLi', '退出 D3200 Bridge'),
        ]) {
          expect(mainMenuEntries['$id.title'], zh);
        }
        // A dead standard item with no action/target used to sit here and was
        // permanently disabled by AppKit; it must not come back.
        expect(xib, isNot(contains('Preferences…')));
        expect(xib, isNot(contains('keyEquivalent=","')));
      },
    );

    test('the main window title is the product name', () {
      expect(
        RegExp(r'<window title="D3200 Bridge"').hasMatch(xib),
        isTrue,
        reason: 'the window title must show the product name, not a placeholder',
      );
      final windowTag = RegExp(r'<window\b[^>]*>').firstMatch(xib)?.group(0);
      expect(windowTag, isNotNull);
      // The title replacement must not disturb silent start or the window
      // class the AppDelegate and window channels rely on.
      expect(windowTag!, contains('visibleAtLaunch="NO"'));
      expect(windowTag, contains('customClass="MainFlutterWindow"'));
      expect(windowTag, contains('releasedWhenClosed="NO"'));
      expect(xib, isNot(contains('APP_NAME')));
      expect(mainMenuEntries['QvC-M9-y7g.title'], 'D3200 Bridge');
    });

    test('the Window menu keeps Close first with the default ⌘W', () {
      final windowStart = xib.indexOf('systemMenu="window"');
      expect(windowStart, greaterThanOrEqualTo(0));
      final window = xib.substring(
        windowStart,
        xib.indexOf('</menu>', windowStart),
      );
      expect(itemTitles(window), <String>[
        'Close',
        '---',
        'Minimize',
        'Zoom',
        '---',
        'Bring All to Front',
      ]);
      for (final (id, zh) in const <(String, String)>[
        ('Td7-aD-5lo', '窗口'),
        ('W22-Cl-001', '关闭窗口'),
        ('OY7-WF-poV', '最小化'),
        ('R4o-n2-Eq4', '缩放'),
        ('LE2-aR-0XJ', '全部置于顶层'),
      ]) {
        expect(mainMenuEntries['$id.title'], zh);
      }

      final close = itemBlock('Close');
      expect(close, isNotNull);
      expect(close!, contains('keyEquivalent="w"'));
      expect(
        close,
        isNot(contains('keyEquivalentModifierMask')),
        reason: 'no explicit mask keeps the default Command modifier (⌘W)',
      );
      expect(close, contains('selector="closeMainWindow:"'));
      expect(close, contains('target="Voe-Tx-rLC"'));
      // The explicit target is the AppDelegate object, not the first
      // responder; the selector must be answerable by that object.
      final delegateStart = xib.indexOf('<customObject id="Voe-Tx-rLC"');
      expect(delegateStart, greaterThanOrEqualTo(0));
      final delegateObject = xib.substring(
        delegateStart,
        xib.indexOf('</customObject>', delegateStart),
      );
      expect(delegateObject, contains('customClass="AppDelegate"'));
    });

    test('localizing the titles keeps selectors, keys and system menus', () {
      // The localization pass only changed title strings: selectors,
      // key equivalents and the five system-menu roles stay byte-identical.
      expect(RegExp(r'\bselector="').allMatches(xib).length, 40);
      expect(RegExp(r'target="-1"').allMatches(xib).length, 39);
      expect(RegExp(r'\bkeyEquivalent="').allMatches(xib).length, 19);
      expect(RegExp(r'<menuItem\b').allMatches(xib).length, 60);
      expect(RegExp(r'isSeparatorItem="YES"').allMatches(xib).length, 9);
      expect(
        RegExp(r'systemMenu="([^"]+)"')
            .allMatches(xib)
            .map((match) => match.group(1)!)
            .toList(),
        <String>['main', 'apple', 'services', 'window', 'help'],
      );

      expect(
        itemBlock('About D3200 Bridge'),
        contains('selector="orderFrontStandardAboutPanel:"'),
      );
      expect(itemBlock('Undo'), contains('selector="undo:"'));
      expect(itemBlock('Redo'), contains('selector="redo:"'));
      expect(itemBlock('Select All'), contains('selector="selectAll:"'));
      expect(itemBlock('Quit D3200 Bridge'), contains('selector="terminate:"'));
      expect(
        itemBlock('Hide Others'),
        contains('selector="hideOtherApplications:"'),
      );
      expect(
        itemBlock('Show All'),
        contains('selector="unhideAllApplications:"'),
      );
      expect(itemBlock('Close'), contains('selector="closeMainWindow:"'));
      expect(itemBlock('Close'), contains('target="Voe-Tx-rLC"'));

      for (final entry in const <String, String>{
        'Hide D3200 Bridge': 'h',
        'Hide Others': 'h',
        'Quit D3200 Bridge': 'q',
        'Undo': 'z',
        'Redo': 'Z',
        'Cut': 'x',
        'Copy': 'c',
        'Paste': 'v',
        'Paste and Match Style': 'V',
        'Select All': 'a',
        'Find Next': 'g',
        'Find Previous': 'G',
        'Use Selection for Find': 'e',
        'Jump to Selection': 'j',
        'Show Spelling and Grammar': ':',
        'Check Document Now': ';',
        'Enter Full Screen': 'f',
        'Close': 'w',
      }.entries) {
        expect(
          RegExp(
            '<menuItem title="${RegExp.escape(entry.key)}"[^>]*'
            'keyEquivalent="${RegExp.escape(entry.value)}"',
          ).hasMatch(xib),
          isTrue,
          reason: '${entry.key} must keep keyEquivalent ${entry.value}',
        );
      }

      expect(
        itemBlock('Find and Replace…'),
        contains('keyEquivalentModifierMask" option="YES" command="YES"'),
      );
      expect(
        itemBlock('Paste and Match Style'),
        contains('keyEquivalentModifierMask" option="YES" command="YES"'),
      );
      expect(
        itemBlock('Hide Others'),
        contains('keyEquivalentModifierMask" option="YES" command="YES"'),
      );
      expect(
        itemBlock('Enter Full Screen'),
        contains('keyEquivalentModifierMask" control="YES" command="YES"'),
      );
    });

    test('⌘F is not claimed by any menu item', () {
      // The owner removed the ⌘F search shortcut, which used to live on the
      // two Find items. ⌃⌘F (进入全屏) is a different chord and stays; any
      // other f-keyed menu item would swallow ⌘F again.
      final fItems = RegExp(r'<menuItem title="([^"]*)"[^>]*keyEquivalent="f"')
          .allMatches(xib)
          .map((match) => match.group(1)!)
          .toList();
      expect(fItems, <String>['Enter Full Screen']);

      // The item that used to own ⌘F is gone entirely. The ⌘W close command
      // must survive the deletion, still wired to the AppDelegate.
      expect(xib, isNot(contains('title="查找…"')));
      expect(xib, isNot(contains('title="Find…"')));
      final close = itemBlock('Close');
      expect(close, isNotNull);
      expect(close!, contains('keyEquivalent="w"'));
      expect(close, contains('selector="closeMainWindow:"'));
    });
  });

  group('sound settings deep link', () {
    final channelStart = windowSource.indexOf('final class AudioInputChannel');
    final channelSource =
        channelStart < 0 ? '' : windowSource.substring(channelStart);

    test('uses the macOS 14 Sound-Settings pane with no legacy fallback', () {
      expect(channelStart, isNonNegative);
      expect(
        channelSource,
        contains(
          'x-apple.systempreferences:com.apple.Sound-Settings.extension',
        ),
      );
      expect(
        channelSource,
        isNot(
          contains(
            'x-apple.systempreferences:com.apple.preference.sound?input',
          ),
        ),
        reason: 'the macOS 14 baseline has no legacy preference pane',
      );
      expect(
        RegExp(r'[#@]available\(\s*macOS\s+1[0-3](?:\.|\s|,|\))')
            .hasMatch(channelSource),
        isFalse,
        reason: 'no macOS 12/13 availability dead code on the 14 baseline',
      );
      expect(
        channelSource,
        contains('soundSettingsURL(macOSMajorVersion:'),
        reason: 'the deep link stays one pure function for existing call sites',
      );
    });

    test('Runner sources carry no macOS 12/13 availability dead code', () {
      final availabilityGuard = RegExp(
        r'[#@]available\(\s*macOS\s+1[0-3](?:\.|\s|,|\))',
      );
      final offenders = <String>[];
      for (final entity
          in Directory('macos/Runner').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.swift')) continue;
        final source = entity.readAsStringSync();
        if (availabilityGuard.hasMatch(source) ||
            source.contains('com.apple.preference.sound') ||
            source.contains('LoginItemMessage.macos12') ||
            source.contains('case macos12')) {
          offenders.add(entity.path);
        }
      }
      expect(
        offenders,
        isEmpty,
        reason: 'the macOS 14 deployment target uses SMAppService and the '
            'Sound-Settings pane directly',
      );
    });

    test('the popover fallback reuses the same baseline link', () {
      final fallback = slice(
        native,
        'private func openSoundInputSettings()',
        'private func selectProfile(',
      );
      expect(
        fallback,
        contains('soundSettingsURL('),
        reason: 'both call sites must share the one baseline link function',
      );
      expect(
        fallback,
        isNot(contains('com.apple.Sound-Settings.extension')),
      );
      expect(
        fallback,
        isNot(contains('com.apple.preference.sound')),
      );
    });
  });

  group('native copy and frozen labels', () {
    final popover = popoverSource;

    test('frozen labels agree across ARB, Swift default table and snapshot', () {
      final connecting = RegExp(r'static let connecting = "([^"]+)"')
          .firstMatch(popover)!
          .group(1)!;
      final unknown = RegExp(r'static let takeStateUnknown = "([^"]+)"')
          .firstMatch(popover)!
          .group(1)!;
      expect(connecting, '正在连接…');
      expect(unknown, '录音状态待确认');

      // Three-way consistency: ARB zh == MenuBarStrings.zh (resolved through
      // the frozen labels) == MenuBarFrozenLabels. The Dart snapshot reads
      // both labels from the generated localizations instead of carrying a
      // frozen literal of its own.
      expect(arbZh['menuStateConnecting'], connecting);
      expect(arbZh['menuStateTakeUnknown'], unknown);
      expect(zhStrings['stateConnecting'], connecting);
      expect(zhStrings['stateTakeUnknown'], unknown);
      expect(
        menuBarStrings,
        contains('stateConnecting: MenuBarFrozenLabels.connecting,'),
      );
      expect(
        menuBarStrings,
        contains('stateTakeUnknown: MenuBarFrozenLabels.takeStateUnknown,'),
      );
      expect(snapshotDart, contains('l.menuStateConnecting'));
      expect(snapshotDart, contains('l.menuStateTakeUnknown'));
      expect(snapshotDart, isNot(contains('_connectingLabel')));
      expect(snapshotDart, isNot(contains("'$connecting'")));
      expect(snapshotDart, isNot(contains("'$unknown'")));

      // English must actually differ; otherwise the frozen comparison would
      // silently match the English labels too.
      expect(arbEn['menuStateConnecting'], isNot(connecting));
      expect(arbEn['menuStateTakeUnknown'], isNot(unknown));
      expect(arbEn['menuStateConnecting'], isA<String>());
      expect(arbEn['menuStateTakeUnknown'], isA<String>());
      expect(
        RegExp(
          r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]',
        ).hasMatch(arbEn['menuStateConnecting']! as String),
        isFalse,
      );
      expect(
        RegExp(
          r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]',
        ).hasMatch(arbEn['menuStateTakeUnknown']! as String),
        isFalse,
      );
    });

    test('the legacy menu and the popover share one default table wording', () {
      for (final (field, zh) in const [
        ('startRecording', '开始录音'),
        ('pauseRecording', '暂停录音'),
        ('resumeRecording', '继续录音'),
        ('stopRecording', '结束录音'),
      ]) {
        expect(zhStrings[field], zh, reason: 'default table $field');
        expect(
          native,
          contains('makeItem(strings.$field,'),
          reason: 'legacy menu item $field must read the active table',
        );
        expect(
          popover,
          contains('title: strings.$field,'),
          reason: 'popover row $field must read the active table',
        );
      }
      for (final (field, zh) in const [
        ('cancelQueuedStart', '取消自动开始'),
        ('stopScan', '停止扫描'),
        ('connectDevice', '连接设备'),
        ('more', '更多…'),
        ('openWorkbench', '打开工作台'),
      ]) {
        expect(zhStrings[field], zh, reason: 'default table $field');
        expect(popover, contains('title: strings.$field'));
      }
    });

    test('the string table merges only known string fields', () {
      final fields = RegExp(r'^\s*var (\w+): String$', multiLine: true)
          .allMatches(menuBarStrings)
          .map((match) => match.group(1)!)
          .toList();
      expect(fields, hasLength(58));
      expect(menuBarStrings, contains('var revision: Int = 0'));
      expect(
        menuBarStrings,
        contains('static private(set) var current = MenuBarStrings.zh'),
      );
      expect(
        menuBarStrings,
        contains('static private(set) var previous = MenuBarStrings.zh'),
      );
      expect(
        menuBarStrings,
        contains('static func activate(_ next: MenuBarStrings)'),
      );
      expect(menuBarStrings, contains('static func resetForTesting()'));
      expect(
        menuBarStrings,
        contains('func merging(_ values: [String: Any]) -> MenuBarStrings'),
      );
      for (final field in fields) {
        expect(
          menuBarStrings,
          contains(
            'if let v = values["$field"] as? String { copy.$field = v }',
          ),
          reason: 'merging must copy the String value for $field',
        );
      }
      // Only the known 58 fields are read; unknown keys and non-String values
      // fall through untouched.
      expect('values["'.allMatches(menuBarStrings).length, 58);
      expect(menuBarStrings, contains('var copy = self'));
      expect(menuBarStrings, isNot(contains('values["locale"]')));
    });

    test('the snapshot key contract stays 25 keys / 29 literals', () {
      // Re-asserted next to the localization changes so a menu-title edit can
      // never sneak a snapshot key in.
      final swiftBlock = slice(native, 'private enum SnapshotKey {', '\n  }\n');
      expect(
        RegExp(r'static let \w+ = "([^"]+)"').allMatches(swiftBlock).length,
        29,
      );
      expect(
        RegExp(r"'([A-Za-z][A-Za-z0-9]*)':")
            .allMatches(
              slice(
                snapshotDart,
                'class MenuBarSnapshot {',
                'static MenuBarSnapshot fromController',
              ),
            )
            .length,
        25,
      );
    });
  });

  group('popover reopen suppression', () {
    final popover = File('macos/Runner/MenuBar/MenuBarPopover.swift')
        .readAsStringSync();

    test('the reopen window runs on the monotonic clock', () {
      final start = popover.indexOf('var closedRecently: Bool');
      expect(start, greaterThanOrEqualTo(0));
      final end = popover.indexOf('func updateContentSize()', start);
      expect(end, greaterThan(start));
      final body = popover.substring(start, end);

      expect(body, contains('ProcessInfo.processInfo.systemUptime'));
      expect(body, contains('closedRecently(atUptime:'));
      expect(
        body,
        isNot(contains('Date(')),
        reason: 'a wall-clock jump would disable the status-item click',
      );
      expect(body, isNot(contains('timeIntervalSince')));
      expect(body, isNot(contains('lastCloseAt')));
    });

    test('closing the popover records the uptime timestamp', () {
      final start = popover.indexOf('func popoverDidClose(');
      expect(start, greaterThanOrEqualTo(0));
      final end = popover.indexOf('\n  }\n', start);
      expect(end, greaterThan(start));
      final body = popover.substring(start, end);

      expect(body, contains('lastCloseUptime'));
      expect(body, contains('ProcessInfo.processInfo.systemUptime'));
      expect(body, isNot(contains('Date(')));
    });

    test('the status-item click path suppresses an immediate reopen', () {
      final start = native.indexOf('@objc private func statusItemClicked(');
      expect(start, greaterThanOrEqualTo(0));
      final end = native.indexOf('/// Shows the frozen legacy menu', start);
      expect(end, greaterThan(start));
      final body = native.substring(start, end);

      final closeBranch = body.indexOf('if popoverController.isShown {');
      expect(closeBranch, greaterThanOrEqualTo(0));

      final guard = body.indexOf(
        'guard !popoverController.closedRecently else { return }',
      );
      expect(
        guard,
        greaterThan(closeBranch),
        reason: 'an open popover must still take the close branch first',
      );

      final showToggle = body.lastIndexOf(
        'popoverController.toggle(relativeTo: button)',
      );
      expect(
        showToggle,
        greaterThan(guard),
        reason: 'the show-path toggle must run after the suppression guard',
      );
    });
  });

  group('unbind confirmation', () {
    test('alert carries the required wording and only confirms explicitly', () {
      final alertBody = slice(
        native,
        'private func presentUnbindConfirmation()',
        'private func makeUnbindAlert()',
      );
      // The wording and button labels come from the active string table; the
      // default zh values keep the frozen unbind contract.
      expect(zhStrings['unbindTitle'], '确认解绑？');
      expect(zhStrings['unbindBody1'], '解绑命令与飞书相同，payload 00。');
      expect(zhStrings['unbindBody2'], '解绑不会清空录音或恢复出厂。');
      expect(zhStrings['unbindBody3'], '成功后会断开连接。');
      expect(zhStrings['unbindBody4'], '解绑只移除本机的绑定记录，设备上的录音仍会保留。');
      expect(zhStrings['cancel'], '取消');
      expect(zhStrings['unbind'], '解绑');
      final alertFactory = slice(
        native,
        'private func makeUnbindAlert()',
        '@objc private func quit()',
      );
      expect(alertFactory, contains('alert.messageText = strings.unbindTitle'));
      for (final field in const [
        'unbindBody1',
        'unbindBody2',
        'unbindBody3',
        'unbindBody4',
      ]) {
        expect(
          alertFactory,
          contains('strings.$field,'),
          reason: 'the alert body must read strings.$field',
        );
      }
      expect(alertFactory, contains('].joined(separator: "\\n")'));
      // Cancel is first and Escape, Unbind is second and destructive, so
      // Return answers the alert with Cancel.
      expect(alertFactory, contains('alert.addButton(withTitle: strings.cancel)'));
      expect(alertFactory, contains('alert.addButton(withTitle: strings.unbind)'));
      expect(
        alertFactory.indexOf('alert.addButton(withTitle: strings.cancel)'),
        lessThan(
          alertFactory.indexOf('alert.addButton(withTitle: strings.unbind)'),
        ),
      );
      expect(
        alertFactory,
        contains(r'alert.buttons.first?.keyEquivalent = "\u{1b}"'),
      );
      expect(
        alertFactory,
        contains('alert.buttons[1].hasDestructiveAction = true'),
      );
      expect(alertBody, contains('alert.runModal()'));
      expect(
        alertBody,
        contains('guard response == .alertSecondButtonReturn else { return }'),
      );
      // The popover unbind sheet is gone; the legacy path must still close
      // the popover first and build the shared alert.
      expect(alertBody, contains('closePopover(animated: false)'));
      expect(alertBody, contains('let alert = makeUnbindAlert()'));
      expect(
        alertBody.indexOf('closePopover(animated: false)'),
        lessThan(alertBody.indexOf('runModal()')),
        reason: 'never leave the transient popover under a modal alert',
      );
      expect(
        alertBody.indexOf('let alert = makeUnbindAlert()'),
        lessThan(alertBody.indexOf('runModal()')),
      );
      // Cancel must return before the command is sent.
      expect(
        alertBody.indexOf('guard response == .alertSecondButtonReturn'),
        lessThan(alertBody.indexOf('invoke("unbindDevice")')),
      );
    });

    test('the modal is presented after the menu tracking turn ends', () {
      final unbindBody = slice(
        native,
        '@objc private func unbindDevice()',
        'private func presentUnbindConfirmation()',
      );
      expect(unbindBody, contains('DispatchQueue.main.async'));
      expect(unbindBody, contains('guard !unbindAlertVisible else { return }'));
      expect(
        unbindBody,
        contains('presentUnbindConfirmation()'),
        reason: 'the legacy selector must still route into the confirmation',
      );
      expect(
        unbindBody.contains('runModal'),
        isFalse,
        reason: 'runModal during menu tracking deadlocks AppKit',
      );
    });

    test('no experimental 00 01 clear-recordings payload or force unwraps', () {
      expect(native, isNot(contains('00 01')));
      expect(native, isNot(contains('0x00')));
      expect(
        native,
        isNot(matches(RegExp(r'payload:\s*const\s*\[\s*0x00\s*,\s*0x01\s*\]'))),
      );
      expect(native, isNot(contains('as!')));
      expect(native, isNot(contains('try!')));
      expect(native, isNot(contains('removeAllItems')));
    });
  });

  group('legacy menu entries', () {
    test('disconnect, bind and unbind keep their legacy selectors', () {
      expect(zhStrings['disconnectDevice'], '断开连接');
      expect(zhStrings['bindDevice'], '绑定设备');
      expect(zhStrings['unbindDevice'], '解绑设备…');
      expect(
        native,
        contains('makeItem(strings.disconnectDevice, #selector(disconnectDevice))'),
      );
      expect(native, contains('makeItem(strings.bindDevice, #selector(bindDevice))'));
      expect(
        native,
        contains('makeItem(strings.unbindDevice, #selector(unbindDevice))'),
      );
      // The popover never owned these commands: its unreachable action
      // cases and the unbind-sheet callback were deleted and neither may
      // return.
      for (final symbol in const [
        'onUnbind',
        'presentUnbindConfirmationForPopover',
      ]) {
        expect(
          native,
          isNot(contains(symbol)),
          reason: '$symbol is dead code',
        );
      }
    });

    test('the legacy audio profile menu keeps four modes and checkmarks', () {
      final profileBody = slice(
        native,
        'private func makeAudioProfileMenu()',
        'private func applyStaticTitles()',
      );
      // The menu consumes the one shared option list instead of keeping a
      // second copy of the four (id, title) tuples.
      expect(profileBody, contains('MenuBarProfileOptions.all'));
      expect(profileBody, isNot(contains('("far", "远端")')));
      expect(profileBody, isNot(contains('("off", "原声")')));
      expect(zhStrings['audioProfileMenuTitle'], '声场模式');
      expect(
        profileBody,
        contains('NSMenuItem(title: strings.audioProfileMenuTitle'),
      );
      expect(profileBody, contains('#selector(chooseAudioProfile(_:))'));
      expect(profileBody, contains('item.representedObject = '));
      expect(profileBody, contains('item.state = '));
      expect(profileBody, contains('profileItems['));

      // Exactly these four (id, field) tuples, in the settings-page order:
      // the bypass mode stays last so both surfaces agree on the segments.
      // The titles come from the active table.
      final options = slice(
        popoverSource,
        'enum MenuBarProfileOptions {',
        '\n}',
      );
      expect(options, contains('let strings = MenuBarStrings.current'));
      var lastId = -1;
      for (final tuple in const [
        ('far', 'profileFar', '远端'),
        ('shirt', 'profileShirt', '衣领'),
        ('close', 'profileClose', '贴嘴'),
        ('off', 'profileOff', '原声'),
      ]) {
        expect(options, contains('id: "${tuple.$1}"'));
        expect(options, contains('title: strings.${tuple.$2}'));
        expect(zhStrings[tuple.$2], tuple.$3);
        final at = options.indexOf('"${tuple.$1}"');
        expect(at, greaterThan(lastId), reason: 'shared option order');
        lastId = at;
      }

      // A localization push re-applies the legacy titles too.
      final staticTitles = slice(
        native,
        'private func applyStaticTitles()',
        'private func makeConnectMenu()',
      );
      expect(
        staticTitles,
        contains('audioProfileRootItem?.title = strings.audioProfileMenuTitle'),
      );
      expect(
        staticTitles,
        contains('for option in MenuBarProfileOptions.all {'),
      );
      expect(
        staticTitles,
        contains('profileItems[option.id]?.title = option.title'),
      );

      final selectBody = slice(
        native,
        'private func selectProfile(',
        'private func applyAudioProfile(',
      );
      expect(
        selectBody,
        contains('guard profileItems[id] != nil else { return }'),
      );
      expect(selectBody, contains('item.state = key == id ? .on : .off'));

      final applyBody = slice(
        native,
        'private func applyAudioProfile(',
        '@objc private func chooseAudioProfile(',
      );
      expect(applyBody, contains('selectProfile(id)'));
      expect(
        applyBody,
        contains('channel?.invokeMethod("setAudioProfile", arguments: id)'),
      );

      // Both the channel update and the snapshot feed the same checkmark
      // owner; no second popover path may appear.
      expect(native, contains('self?.selectProfile(profile)'));
      expect(
        renderBodyOf(native),
        contains('if !profile.isEmpty {'),
        reason: 'the snapshot profile still drives the legacy checkmark',
      );
      expect(renderBodyOf(native), contains('selectProfile(profile)'));
    });

    test('compact footer mode never hides the legacy connection entries', () {
      final compact = slice(
        renderBodyOf(native),
        'if popoverFooterMenuActive {',
        '} else {',
      );
      for (final item in const [
        'disconnectItem',
        'bindItem',
        'unbindItem',
        'connectRoot',
      ]) {
        expect(
          compact,
          isNot(contains('$item?.isHidden = true')),
          reason: '$item belongs to the legacy menu and must stay reachable',
        );
      }
    });
  });

  group('in-app alert presentation', () {
    final alertSegmentStart = native.indexOf('private func layoutAlertBadge()');
    final makeItemStart = native.indexOf('private func makeItem(');
    final alertSegment =
        alertSegmentStart >= 0 && makeItemStart > alertSegmentStart
        ? native.substring(alertSegmentStart, makeItemStart)
        : '';

    test('the alert methods keep the frozen order and end at makeItem', () {
      expect(alertSegmentStart, greaterThanOrEqualTo(0));
      expect(makeItemStart, greaterThan(alertSegmentStart));
      expect(
        'private func makeItem('.allMatches(native).length,
        1,
        reason: 'makeItem must keep exactly one definition',
      );
      var last = -1;
      for (final method in const [
        'private func layoutAlertBadge()',
        'private func startAlertObservation()',
        'private func refreshAlertPresentation()',
        'private func applyAlertState(',
        'private func markAlertsReadIfNeeded()',
      ]) {
        final at = alertSegment.indexOf(method);
        expect(
          at,
          greaterThan(last),
          reason: '$method must keep the frozen order',
        );
        last = at;
      }
      // The dot comment belongs to the layout helper, never to the
      // mark-read method that closes the segment.
      expect(
        alertSegment.indexOf('/// The dot sits on the icon'),
        allOf(
          greaterThanOrEqualTo(0),
          lessThan(
            alertSegment.indexOf('private func markAlertsReadIfNeeded()'),
          ),
        ),
      );
    });

    test('the shared service is reached only through the main-actor seam', () {
      expect(
        native,
        contains('@MainActor private enum NotificationServiceAccess'),
      );
      final seamStart = native.indexOf(
        '@MainActor private enum NotificationServiceAccess',
      );
      final seamEnd = native.indexOf('final class MenuBarController', seamStart);
      expect(seamStart, greaterThanOrEqualTo(0));
      expect(seamEnd, greaterThan(seamStart));
      final seam = native.substring(seamStart, seamEnd);
      expect('NotificationService.shared'.allMatches(native).length, 3);
      expect(
        'NotificationService.shared'.allMatches(seam).length,
        3,
        reason: 'every service read goes through the seam',
      );
      expect(seam, contains('static func snapshot()'));
      expect(seam, contains('static func setOnDidChange('));
      expect(seam, contains('static func markAllRead()'));
      expect(seam, contains('static func setAlertLocale('));
      expect(seam, contains('static func alertLocaleIdentifier()'));

      final controller = native.substring(
        native.indexOf('final class MenuBarController'),
      );
      expect(
        controller,
        isNot(contains('NotificationService.shared')),
        reason: 'the controller must not read the service directly',
      );
      expect(controller, isNot(contains('AppAlertEvent')));
      expect(
        native,
        isNot(contains('MainActor.assumeIsolated')),
        reason: 'the seam hops with Task and never uses assumeIsolated',
      );
    });

    test('the will-show hook marks alerts read without polling', () {
      final installBody = slice(
        native,
        'func install(flutterViewController: FlutterViewController, window: NSWindow) {',
        'private func statusItemTiming() -> Int? {',
      );
      expect(
        installBody,
        contains('popoverController.onWillShow = { [weak self] in'),
      );
      expect(installBody, contains('self?.markAlertsReadIfNeeded()'));
      expect(installBody, contains('startAlertObservation()'));
      expect(
        installBody.indexOf('startAlertObservation()'),
        lessThan(installBody.indexOf('audioInputMonitor.startMonitoring')),
        reason: 'the alert observer starts with the status item',
      );
      final installForTesting = slice(
        native,
        'func installForTesting() {',
        'func uninstallForTesting() {',
      );
      expect(
        installForTesting,
        isNot(contains('startAlertObservation')),
        reason: 'a test-owned controller must not touch the shared service',
      );

      // Reading the dot away never mutates the local cache or the list.
      final mark = slice(
        native,
        'private func markAlertsReadIfNeeded()',
        'private func makeItem(',
      );
      expect(
        mark,
        contains('guard notificationUnreadCount > 0 else { return }'),
      );
      expect(mark, contains('Task { @MainActor in'));
      expect(mark, contains('NotificationServiceAccess.markAllRead()'));
      expect(mark, isNot(contains('layoutAlertBadge')));
      expect(mark, isNot(contains('notificationRecent')));
      expect(alertSegment, isNot(contains('Timer')));
    });

    test('observation pushes through onDidChange with no timer', () {
      final observation = slice(
        native,
        'private func startAlertObservation()',
        'private func refreshAlertPresentation()',
      );
      expect(observation, contains('NotificationServiceAccess.setOnDidChange'));
      expect(observation, contains('Task { @MainActor in'));
      expect(observation, contains('refreshAlertPresentation()'));
      expect(observation, isNot(contains('Timer')));
      expect(observation, isNot(contains('DispatchQueue.main.asyncAfter')));
    });

    test('the dot is a subview and the symbol is cached by name', () {
      expect(
        native,
        contains('private final class StatusAlertBadgeView: NSView'),
      );
      expect(native, contains('button.addSubview('));
      expect(native, contains('imageRect(forBounds:'));
      expect(native, contains('alertBadge?.isHidden = unreadCount == 0'));
      expect(
        native,
        contains('private var symbolImages: [String: NSImage] = [:]'),
      );
      expect(
        native,
        contains('private func statusSymbolImage(_ name: String)'),
      );
      // One construction site behind the cache; the render path reuses it.
      expect('NSImage(systemSymbolName:'.allMatches(native).length, 1);
      expect(renderBodyOf(native), contains('statusSymbolImage(symbolName)'));
      expect(renderBodyOf(native), contains('layoutAlertBadge()'));
      final symbolStart = native.indexOf('private func statusSymbolImage(');
      expect(
        symbolStart,
        greaterThan(native.indexOf('// MARK: - Rendering')),
      );
      expect(symbolStart, lessThan(native.indexOf('private func render()')));
    });

    test('the context and the typed action carry the new data', () {
      final contextBody = slice(
        native,
        'private func updatePopoverContext(force: Bool = false)',
        'private func handlePopoverAction(',
      );
      expect(
        contextBody,
        contains('defaultInputState: MenuBarDefaultInputState.from('),
      );
      expect(
        contextBody,
        contains('isDefault: audioInputMonitor.status.isDefault'),
      );
      expect(contextBody, contains('recentAlerts: notificationRecent'));
      expect(contextBody, isNot(contains('MenuBarDefaultInputRow')));
      expect(contextBody, isNot(contains('defaultInputWarning')));
      expect(
        contextBody,
        contains('popoverController?.update(context: context, force: true)'),
        reason: 'a localization push forces the popover to re-apply',
      );
      expect(
        contextBody,
        contains(
          'stateLabel: storedString(SnapshotKey.stateLabel) ?? strings.stateDisconnected',
        ),
      );

      final handler = slice(
        native,
        'private func handlePopoverAction(',
        '@objc private func connectBoundDevice()',
      );
      expect(handler, contains('case .setAudioProfile(let id):'));
      expect(handler, contains('applyAudioProfile(id)'));
    });
  });

  group('localization push', () {
    test('the soundcore/menubar channel routes updateLocalization', () {
      expect(native, contains('call.method == "updateLocalization"'));
      expect(
        native,
        contains('handleLocalizationCall(arguments: call.arguments, result: result)'),
      );
      final handler = slice(
        native,
        'func handleLocalizationCall(arguments: Any?, result: @escaping FlutterResult)',
        'func applyLocalization(_ payload: [String: Any])',
      );
      expect(handler, contains('guard let payload = arguments as? [String: Any]'));
      expect(handler, contains('let locale = payload["locale"] as? String'));
      expect(handler, contains('locale == "zh" || locale == "en"'));
      expect(handler, contains('payload["strings"] is [String: Any]'));
      expect(handler, contains('code: "bad_args"'));
      expect(
        handler,
        contains('message: "updateLocalization expects {locale: zh|en, strings: map}"'),
      );
      expect(handler, contains('applyLocalization(payload)'));
      expect(handler, contains('result(nil)'));
    });

    test('applyLocalization swaps the table and refreshes every surface', () {
      final applyBody = slice(
        native,
        'func applyLocalization(_ payload: [String: Any])',
        'private static func boolValue(',
      );
      expect(applyBody, contains('let merged = strings.merging(values)'));
      expect(
        applyBody,
        contains('if merged == strings && locale == stringsLocale {'),
        reason: 'the same locale and table must not repaint',
      );
      expect(applyBody, contains('previousStrings = strings'));
      expect(applyBody, contains('next.revision = strings.revision + 1'));
      expect(applyBody, contains('strings = next'));
      expect(applyBody, contains('stringsLocale = locale'));
      expect(applyBody, contains('MenuBarStrings.activate(next)'));
      expect(applyBody, contains('applyStaticTitles()'));
      expect(applyBody, contains('renderedKey = ""'));
      expect(applyBody, contains('render()'));
      expect(applyBody, contains('updatePopoverContext(force: true)'));
      expect(
        applyBody,
        contains('let localeIdentifier = locale == "zh" ? "zh_CN" : "en_US"'),
      );
      expect(applyBody, contains('Task { @MainActor [weak self] in'));
      expect(
        applyBody,
        contains('NotificationServiceAccess.setAlertLocale(localeIdentifier)'),
      );
      expect(applyBody, contains('self?.refreshAlertPresentation()'));
      expect(
        applyBody,
        contains('alertBadge?.setAccessibilityLabel(strings.badgeUnread)'),
      );
      expect(
        applyBody,
        isNot(contains('MainActor.assumeIsolated')),
        reason: 'the formatter hop uses Task and never uses assumeIsolated',
      );

      // The controller stores the active and previous tables and starts in zh.
      expect(native, contains('private var strings = MenuBarStrings.zh'));
      expect(
        native,
        contains('private var previousStrings = MenuBarStrings.zh'),
      );
      expect(native, contains('private var stringsLocale = "zh"'));

      // Static titles are re-applied to every one-shot menu item.
      final staticTitles = slice(
        native,
        'private func applyStaticTitles()',
        'private func makeConnectMenu()',
      );
      for (final item in const [
        'disconnectItem',
        'bindItem',
        'unbindItem',
        'startItem',
        'pauseItem',
        'resumeItem',
        'stopItem',
        'showWindowItem',
        'quitItem',
        'connectRoot',
        'connectOfflineItem',
        'scanItem',
        'stopScanItem',
        'audioProfileRootItem',
      ]) {
        expect(
          staticTitles,
          contains('$item?.title = strings.'),
          reason: '$item must be retitled after a localization push',
        );
      }
    });

    test('render includes the table revision and reads the active table', () {
      final renderBody = renderBodyOf(native);
      expect(renderBody, contains('"rev\\(strings.revision)"'));
      expect(
        renderBody,
        contains(
          'let stateLabel = storedString(SnapshotKey.stateLabel) ?? strings.stateDisconnected',
        ),
      );
      expect(
        renderBody,
        contains(
          'statusRow?.title = strings.stateRowPrefix.replacingOccurrences(of: "{value}", with: stateLabel)',
        ),
      );
      expect(
        renderBody,
        contains(
          'deviceRow?.title = strings.deviceRowPrefix.replacingOccurrences(of: "{value}", with: deviceName)',
        ),
      );
      expect(
        renderBody,
        contains(
          'deviceRow?.title = strings.deviceRowPrefix.replacingOccurrences(of: "{value}", with: "")',
        ),
      );
      expect(
        renderBody,
        contains('MenuBarFrozenLabels.isConnecting(stateLabel, current: strings, previous: previousStrings)'),
      );
      expect(
        renderBody,
        contains(
          'MenuBarFrozenLabels.isTakeStateUnknown(stateLabel, current: strings, previous: previousStrings)',
        ),
      );
    });

    test('the debug seam resets the table and exposes localization probes', () {
      final install = slice(
        native,
        'func installForTesting() {',
        'func uninstallForTesting() {',
      );
      expect(install, contains('strings = MenuBarStrings.zh'));
      expect(install, contains('previousStrings = MenuBarStrings.zh'));
      expect(install, contains('stringsLocale = "zh"'));
      expect(install, contains('MenuBarStrings.resetForTesting()'));
      final uninstall = slice(
        native,
        'func uninstallForTesting() {',
        'var statusItemForTesting:',
      );
      expect(uninstall, contains('strings = MenuBarStrings.zh'));
      expect(uninstall, contains('previousStrings = MenuBarStrings.zh'));
      expect(uninstall, contains('stringsLocale = "zh"'));
      expect(uninstall, contains('MenuBarStrings.resetForTesting()'));
      for (final seam in const [
        'var stringsForTesting: MenuBarStrings',
        'var previousStringsForTesting: MenuBarStrings',
        'var stringsLocaleForTesting: String',
        'var renderedKeyForTesting: String',
        'func alertBadgeAccessibilityLabelForTesting() -> String?',
        'func alertLocaleIdentifierForTesting() -> String',
        'var popoverForceApplyCountForTesting: Int',
        'var popoverLayoutMeasureCountForTesting: Int',
        'func makeUnbindAlertForTesting() -> NSAlert',
      ]) {
        expect(native, contains(seam), reason: 'missing debug seam $seam');
      }
    });
  });

  group('tolerant parsing', () {
    test('type checks keep the previous value instead of crashing', () {
      expect(native, contains('guard let dict else { return }'));
      expect(native, contains('guard Thread.isMainThread else {'));
      expect(native, contains('self?.applySnapshot(dict)'));
      // A numeric field can never flip a boolean: only CFBoolean is accepted.
      expect(
        native,
        contains(
          'guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }',
        ),
      );
      // Ints reject booleans, NaN/infinity and absurd magnitudes.
      expect(
        native,
        contains(
          'guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }',
        ),
      );
      expect(native, contains('guard double.isFinite else { return nil }'));
      expect(native, contains('guard abs(double) <= 1_000_000_000 else'));
      // Null clears nullable fields; other wrong types keep the old value.
      expect(native, contains('if raw is NSNull {'));
      // Device elements are validated one by one, capped at eight.
      expect(
        native,
        contains('guard let list = raw as? [Any] else { return }'),
      );
      expect(
        native,
        contains(
          'guard let entry = element as? [String: Any] else { continue }',
        ),
      );
      expect(native, contains('if parsed.count == 8 { break }'));
      expect(
        native,
        contains('let rssi = Self.intValue(entry[SnapshotKey.rssi]) ?? 0'),
      );
      expect(
        native,
        contains(
          'let boundAdvertised = Self.boolValue(entry[SnapshotKey.boundAdvertised]) ?? false',
        ),
      );
    });
  });

  group('termination handshake', () {
    test('prepareForTermination still drives the .terminateLater reply', () {
      expect(native, contains('private enum TerminationPhase {'));
      expect(native, contains('case idle'));
      expect(native, contains('case waiting'));
      expect(native, contains('case replied'));
      expect(
        native,
        contains('private static let terminationTimeout: TimeInterval = 3.0'),
      );
      expect(native, contains('override func applicationShouldTerminate('));
      expect(native, contains('return .terminateLater'));
      expect(
        native,
        contains('NSApp.reply(toApplicationShouldTerminate: true)'),
      );
      expect(native, contains('guard let channel else { return false }'));
      expect(native, contains('completion(result as? Bool ?? false)'));
      // Closing the last window still hides the app instead of quitting; pin
      // the body so an unrelated `return false` elsewhere cannot mask a flip.
      final lastWindowBody = slice(
        native,
        'override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {',
        'override func applicationSupportsSecureRestorableState',
      );
      expect(lastWindowBody, contains('return false'));
      expect(lastWindowBody, isNot(contains('return true')));
    });
  });

  group('window regression', () {
    test('silent start still starts Dart explicitly', () {
      // FlutterViewController's implicit engine starts only once its view is
      // attached to a visible window. Silent start orders the window out
      // before that, so the engine must be created and run explicitly.
      final engineIndex = windowSource.indexOf(
        'FlutterEngine(name: "soundcore.workbench", project: nil)',
      );
      final controllerIndex = windowSource.indexOf(
        'FlutterViewController(\n      engine: flutterEngine,',
      );
      final installIndex = windowSource.indexOf(
        'MenuBarController.shared.install(',
      );
      final runIndex = windowSource.indexOf(
        'flutterEngine.run(withEntrypoint: nil)',
      );
      expect(engineIndex, greaterThanOrEqualTo(0));
      expect(controllerIndex, greaterThan(engineIndex));
      expect(installIndex, greaterThan(controllerIndex));
      expect(
        runIndex,
        greaterThan(installIndex),
        reason: 'Dart may start only after native channels are installed',
      );
      expect(
        windowSource,
        isNot(contains('FlutterViewController()')),
        reason: 'the implicit engine never runs on a silent start',
      );
    });

    test('closing the window hides it instead of destroying the engine', () {
      final closeStart = windowSource.indexOf(
        'override func performClose(_ sender: Any?)',
      );
      expect(closeStart, greaterThanOrEqualTo(0));
      final closeBody = windowSource.substring(closeStart);
      expect(closeBody, contains('orderOut(nil)'));
      expect(
        closeBody,
        isNot(contains('super.performClose')),
        reason: 'super would run the default close/teardown path',
      );
    });

    test('showMainWindow orders the window front and activates the app', () {
      final showBody = slice(
        native,
        '@objc private func showMainWindow()',
        '@objc private func startRecording()',
      );
      expect(showBody, contains('window.makeKeyAndOrderFront(nil)'));
      expect(showBody, contains('NSApp.activate(ignoringOtherApps: true)'));
      expect(native, contains('mainWindow'));
    });

    test('the first launch centers the default-size window once', () {
      final awakeStart = windowSource.indexOf('override func awakeFromNib()');
      expect(awakeStart, greaterThanOrEqualTo(0));
      final awakeEnd = windowSource.indexOf('super.awakeFromNib()', awakeStart);
      expect(awakeEnd, greaterThan(awakeStart));
      final awake = windowSource.substring(awakeStart, awakeEnd);

      // AppKit reports success from setFrameAutosaveName even when no frame
      // has ever been saved, so its return value cannot gate centering.
      expect(awake, isNot(contains('autosaveSet')));
      expect(
        awake,
        contains('WorkbenchWindowFramePolicy.shouldCenter'),
        reason: 'the saved-frame lookup decides whether to center',
      );
      expect(awake, contains('center()'));
      expect(
        awake.indexOf('WorkbenchWindowFramePolicy.shouldCenter'),
        lessThan(awake.indexOf('center()')),
        reason: 'the saved frame is checked before the window is centered',
      );
      expect(
        awake.indexOf('setContentSize(NSSize(width: 1180, height: 760))'),
        lessThan(awake.indexOf('center()')),
        reason: 'the default size is applied before centering',
      );
      expect(awake, contains('setFrameAutosaveName('));
    });
  });

  group('popover footer menu presentation', () {
    final showBody = slice(
      native,
      'private func showLegacyMenuFromPopover(',
      'private func closePopover(',
    );

    test('the footer path switches render into the compact mode only', () {
      expect(showBody, contains('popoverController.isShown'));
      expect(
        showBody,
        contains('guard !popoverFooterMenuActive else { return }'),
      );
      expect(showBody, contains('popoverFooterMenuActive = true'));
      expect(showBody, contains('popoverFooterMenuActive = false'));
      expect(showBody, contains('render()'));
      expect(
        showBody,
        contains(
          'showMenu(legacyMenu, anchoredTo: anchorView, presenter: presenter)',
        ),
      );
      // The old implementation captured visibility before the menu opened and
      // replayed it on close; that is exactly the race this item fixes.
      expect(showBody, isNot(contains('let previous')));
      expect(showBody, isNot(contains('zip(duplicated')));
    });

    test('render is the single writer for the compact duplicate rows', () {
      final renderBody = renderBodyOf(native);
      expect(
        renderBody,
        contains('popoverFooterMenuActive ? "pm1" : "pm0"'),
        reason: 'the presentation mode must enter renderedKey',
      );
      final compact = slice(
        renderBody,
        'if popoverFooterMenuActive {',
        '} else {',
      );
      final hidden = RegExp(r'(\w+)\?\.isHidden = true')
          .allMatches(compact)
          .map((match) => match.group(1)!)
          .toSet();
      expect(hidden, <String>{
        'statusRow',
        'statusDetailRow',
        'errorRow',
        'deviceRow',
        'micBatteryRow',
        'boxBatteryRow',
        'startItem',
        'pauseItem',
        'resumeItem',
        'stopItem',
        'showWindowItem',
        'separatorAfterStatus',
        'separatorBeforeTransport',
      });
      expect(hidden, hasLength(13));
    });

    test('leaving compact mode restores the full menu from the snapshot', () {
      final renderBody = renderBodyOf(native);
      final compactStart = renderBody.indexOf('if popoverFooterMenuActive {');
      final restoreStart = renderBody.indexOf('} else {', compactStart);
      final restoreEnd = renderBody.indexOf(
        'if !profile.isEmpty {',
        restoreStart,
      );
      expect(compactStart, greaterThanOrEqualTo(0));
      expect(restoreStart, greaterThan(compactStart));
      expect(restoreEnd, greaterThan(restoreStart));
      final restore = renderBody.substring(restoreStart, restoreEnd);
      for (final item in <String>[
        'statusRow',
        'startItem',
        'pauseItem',
        'resumeItem',
        'stopItem',
        'showWindowItem',
        'separatorAfterStatus',
        'separatorBeforeTransport',
      ]) {
        expect(
          restore,
          contains('$item?.isHidden = false'),
          reason: 'leaving the footer menu must restore $item',
        );
      }
      // The info rows keep the values computed above; they must not gain a
      // second writer in the restore branch.
      for (final item in <String>[
        'statusDetailRow',
        'errorRow',
        'deviceRow',
        'micBatteryRow',
        'boxBatteryRow',
      ]) {
        expect(restore, isNot(contains('$item?.isHidden = false')));
      }
    });

    test('separators are captured once and derived from visible groups', () {
      expect(native, contains('let separatorAfterStatus = menu.items.last'));
      expect(
        native,
        contains('let separatorBeforeTransport = menu.items.last'),
      );
      expect(
        native,
        contains('let connectSeparatorBeforeCandidates = submenu.items.last'),
      );
      expect(
        native,
        contains('let connectSeparatorAfterCandidates = submenu.items.last'),
      );
      final renderBody = renderBodyOf(native);
      expect(renderBody, contains('let hasCandidates = !devices.isEmpty'));
      expect(
        renderBody,
        contains(
          'connectSeparatorBeforeCandidates?.isHidden = '
          '!(hasCandidates && !offlineName.isEmpty)',
        ),
      );
      expect(
        renderBody,
        contains('connectSeparatorAfterCandidates?.isHidden = !hasCandidates'),
      );
      // The right-click path must not adopt the compact presentation mode.
      // Both menus derive the connect submenu separators from the same visible
      // groups, so an empty group never leaves a leading/double separator.
      final rightClickBody = slice(
        native,
        'private func showLegacyMenu()',
        'private func showLegacyMenuFromPopover(',
      );
      expect(rightClickBody, isNot(contains('popoverFooterMenuActive')));
    });

    test('the debug-only native seam exposes install, snapshot and menu', () {
      expect(native, contains('#if DEBUG'));
      expect(native, contains('extension MenuBarController {'));
      expect(native, contains('func installForTesting()'));
      expect(native, contains('func uninstallForTesting()'));
      expect(native, contains('func applySnapshotForTesting('));
      expect(native, contains('func showFooterMenuForTesting('));
      expect(native, contains('var statusItemForTesting: NSStatusItem?'));
      expect(native, contains('var legacyMenuForTesting: NSMenu?'));
      expect(
        native,
        contains('var popoverControllerForTesting: MenuBarPopoverController?'),
      );
      // Tear-down must remove the test-owned status item and drop the shell.
      expect(
        native,
        contains('NSStatusBar.system.removeStatusItem(statusItem)'),
      );
      expect(native, contains('popoverController = nil'));
      // The seam must never call into the channel from a test. Take the last
      // DEBUG block: the controller also has DEBUG-only production seams
      // (e.g. the headless footer menu switch) earlier in the file.
      final seamStart = native.lastIndexOf('#if DEBUG');
      expect(seamStart, greaterThan(0));
      final seam = native.substring(seamStart);
      expect(seam, isNot(contains('invokeMethod')));
      // Production code must not reach into the Debug-only seam.
      final production = native.substring(0, seamStart);
      expect(production, isNot(contains('ForTesting')));
    });
  });

  group('cold-start timing channel', () {
    test('Dart and Swift agree on the channel name and reply keys', () {
      expect(startupDart, contains("MethodChannel('soundcore/startup')"));
      expect(windowSource, contains('name: "soundcore/startup"'));
      expect(
        startupDart,
        contains("invokeMethod<Object?>('statusItem')"),
        reason: 'Dart must query the native install time',
      );
      expect(windowSource, contains('call.method == "statusItem"'));
      expect(windowSource, contains('"statusItemAgoMs"'));
      expect(startupDart, contains('statusItemAgoMs'));
    });

    test('the handler exists after the messenger and before engine run', () {
      // Dart main runs only at the final line, so a handler installed after it
      // would make the first (and only) query a MissingPluginException.
      final messenger = windowSource.indexOf(
        'let messenger = flutterViewController.engine.binaryMessenger',
      );
      final channel = windowSource.indexOf(
        'let startupChannel = FlutterMethodChannel(',
      );
      final register = windowSource.indexOf(
        'startupChannel.setMethodCallHandler',
      );
      final run = windowSource.indexOf('flutterEngine.run(withEntrypoint: nil)');
      expect(messenger, greaterThanOrEqualTo(0));
      expect(channel, greaterThan(messenger));
      expect(register, greaterThan(channel));
      expect(run, greaterThan(register));
      expect(windowSource, contains('self.startupChannel = startupChannel'));
      expect(
        windowSource,
        contains('MenuBarController.shared.statusItemTimingForChannel()'),
      );
      expect(windowSource, contains('result(["statusItemAgoMs": agoMs])'));
      expect(windowSource, contains('result(["installed": false])'));
      expect(windowSource, contains('result(FlutterMethodNotImplemented)'));
      // No polling: the reply is computed from the uptime clock at call time.
      final handlerBody = slice(
        windowSource,
        'startupChannel.setMethodCallHandler',
        'self.startupChannel = startupChannel',
      );
      expect(handlerBody, isNot(contains('Timer')));
      expect(handlerBody, isNot(contains('DispatchQueue.main.asyncAfter')));
    });

    test('the install timestamp is captured in setupStatusItem only', () {
      expect(
        setupBody,
        contains(
          'statusItemInstalledAt = ProcessInfo.processInfo.systemUptime',
        ),
      );
      expect(
        setupBody.indexOf('statusItem = item'),
        lessThan(setupBody.indexOf('statusItemInstalledAt =')),
        reason: 'the timestamp belongs to the actual installation',
      );
      // setupStatusItem() only runs while the item is nil, so the timestamp
      // cannot move on a repeated install.
      final installBody = slice(
        native,
        'func install(flutterViewController: FlutterViewController, window: NSWindow) {',
        'private func statusItemTiming() -> Int? {',
      );
      expect(installBody, contains('if statusItem == nil {'));
      expect(installBody, contains('setupStatusItem()'));
    });

    test('statusItemTiming uses monotonic uptime, no Date and no timer', () {
      // Slice the function body: a whole-file `Int(` / `statusItem` check is
      // always true elsewhere in the file (e.g. the tolerant Int parser).
      final body = slice(
        native,
        'private func statusItemTiming() -> Int? {',
        'func statusItemTimingForChannel()',
      );
      expect(body, contains('ProcessInfo.processInfo.systemUptime'));
      expect(body, contains('Int((elapsed * 1000).rounded())'));
      expect(body, contains('guard let installedAt = statusItemInstalledAt'));
      expect(
        body,
        isNot(contains('Date(')),
        reason: 'wall-clock math breaks on NTP/clock changes',
      );
      expect(body, isNot(contains('timeIntervalSince1970')));
      expect(body, isNot(contains('Timer')));
      expect(
        native,
        contains('func statusItemTimingForChannel() -> Int?'),
      );
    });
  });

  group('ASR keychain service rename', () {
    test('Dart and native agree on the service and migrate the legacy item', () {
      final secretStore = File(
        'lib/platform/asr_secret_store.dart',
      ).readAsStringSync();
      final dartService = RegExp(
        r"static const String service = '([^']+)';",
      ).firstMatch(secretStore)?.group(1);
      final swiftService = RegExp(
        r'static let service = "([^"]+)"',
      ).firstMatch(windowSource)?.group(1);
      expect(dartService, isNotNull);
      expect(swiftService, dartService);

      // Both retired services must stay reachable for migration. The oldest is
      // assembled from parts so that namespace is not reintroduced as a
      // literal; the preview identifier stays a literal here (and only here).
      final legacyBlock = slice(
        windowSource,
        'static let legacyServices = [',
        '\n  static let account',
      );
      expect(
        legacyBlock,
        contains('["com", "anker", "ankerRecorder", "asr"]'),
      );
      expect(legacyBlock, contains('"dev.d3200.bridge.asr"'));

      final getBody = slice(windowSource, 'case "get":', 'case "set":');
      // Iterate every legacy service, then write the found key into the *new*
      // service. Both anchors are exact: changing the migration target would
      // fail here.
      expect(getBody, contains('for legacyService in Self.legacyServices'));
      expect(
        getBody,
        matches(
          RegExp(
            r'let legacy = Self\.readSecret\(\s*service: legacyService,',
          ),
        ),
      );
      expect(
        getBody,
        matches(
          RegExp(
            r'var migrated = Self\.query\(\s*service: Self\.service,',
          ),
        ),
      );
      expect(getBody, contains('migrated[kSecValueData as String] = data'));
      expect(getBody, contains('_ = operations.add(migrated)'));
      expect(
        getBody,
        contains('self.reply(result, String(data: data, encoding: .utf8))'),
      );
      final deleteBody = slice(windowSource, 'case "delete":', 'default:');
      expect(deleteBody, contains('for legacyService in Self.legacyServices'));

      // The production Keychain path must still call the real Security
      // framework primitives, not only the injectable wrappers.
      final liveBlock = slice(
        windowSource,
        'static let live = Operations(',
        '/// How a method call',
      );
      expect(
        liveBlock,
        contains('SecItemCopyMatching(q as CFDictionary, &item)'),
      );
      expect(liveBlock, contains('SecItemAdd(query as CFDictionary, nil)'));
      expect(
        liveBlock,
        contains(
          'SecItemUpdate(query as CFDictionary, attributes as CFDictionary)',
        ),
      );
      expect(liveBlock, contains('SecItemDelete(query as CFDictionary)'));
    });
  });
}
