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
      for (final method in <String>[
        'updateSnapshot',
        'resumeRecording',
        'disconnectDevice',
        'connectDevice',
        'startScan',
        'stopScan',
        'bindDevice',
        'unbindDevice',
      ]) {
        expect(native, contains('"$method"'), reason: 'native lacks $method');
        expect(mainDart, contains("'$method'"), reason: 'Dart lacks $method');
      }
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

    test('pre-snapshot state shows 未连接 and disables all recording items', () {
      expect(setupBody, contains('makeDisabledItem("状态：未连接")'));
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
      expect(setupBody, contains('makeItem("开始录音"'));
      expect(setupBody, contains('makeItem("暂停录音"'));
      expect(setupBody, contains('makeItem("继续录音"'));
      expect(setupBody, contains('makeItem("结束录音"'));
      expect(setupBody, contains('makeItem("显示主窗口"'));
      expect(setupBody, contains('makeItem("退出 D3200 Bridge"'));
    });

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
        expect(connectBody, contains('makeItem("扫描附近设备"'));
        expect(connectBody, contains('makeItem("停止扫描"'));
        expect(connectBody, contains('scan.isEnabled = false'));
        expect(connectBody, contains('stop.isEnabled = false'));
        // Candidate titles mark the bound device without rebuilding the menu.
        expect(native, contains('slot.title = isBound ? name + " 已绑定" : name'));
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
      expect(renderBody, contains('statusRow?.title = "状态：" + stateLabel'));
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
      expect(
        renderBody,
        contains('connectOfflineItem?.title = "连接 " + offlineName'),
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
      expect(
        native,
        contains(
          r'micBatteryRow?.title = "麦克风电量：\(mic)%" + (micCharging ? "（充电中）" : "")',
        ),
      );
      expect(native, contains('micBatteryRow?.title = "麦克风电量：读取中…"'));
      expect(
        native,
        contains(
          r'boxBatteryRow?.title = "充电盒电量：\(box)%" + (boxCharging ? "（充电中）" : "")',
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
      // mismatch silently freezes the icon on the previous state.
      expect(
        renderBody,
        contains('connecting: stateLabel == MenuBarFrozenLabels.connecting'),
      );
      expect(
        renderBody,
        contains(
          'takeStateUnknown: stateLabel == MenuBarFrozenLabels.takeStateUnknown',
        ),
      );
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
      'every visible title is localized and the product name is spelled out',
      () {
        final titles = RegExp(r'<(?:menuItem|menu)\b[^>]*\btitle="([^"]*)"')
            .allMatches(xib)
            .map((match) => match.group(1)!)
            .toSet();
        expect(titles, isNotEmpty);
        // The root menu title never appears in the menu bar. The product name
        // is the only title that is not translated; AppKit never substitutes
        // the old placeholder, so it has to be the real name.
        titles.remove('Main Menu');
        expect(
          titles,
          containsAll(<String>[
            'D3200 Bridge',
            '关于 D3200 Bridge',
            '隐藏 D3200 Bridge',
            '退出 D3200 Bridge',
          ]),
        );
        expect(
          xib,
          isNot(contains('APP_NAME')),
          reason: 'every placeholder must be replaced with the product name',
        );
        final visible = titles
            .where((title) => !title.contains('D3200 Bridge'))
            .toList();
        expect(visible, isNotEmpty);
        for (final title in visible) {
          expect(
            RegExp(r'[\u4e00-\u9fff]').hasMatch(title),
            isTrue,
            reason: 'menu title "$title" is not localized',
          );
          expect(
            RegExp(r'^[A-Za-z0-9 .,:/…\-]+$').hasMatch(title),
            isFalse,
            reason: 'menu title "$title" is still pure English',
          );
        }
        expect(
          visible,
          containsAll(<String>[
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
          ]),
        );
        for (final english in const [
          'Preferences',
          'Services',
          'About',
          'Hide',
          'Hide Others',
          'Show All',
          'Quit',
          'Edit',
          'Undo',
          'Redo',
          'Cut',
          'Copy',
          'Paste',
          'Delete',
          'Select All',
          'Find',
          'Spelling',
          'Substitutions',
          'Transformations',
          'Speech',
          'View',
          'Window',
          'Close',
          'Minimize',
          'Zoom',
          'Bring All to Front',
          'Help',
        ]) {
          expect(
            titles,
            isNot(contains(english)),
            reason: 'the visible title "$english" must be localized',
          );
        }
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
          '关于 D3200 Bridge',
          '---',
          '服务',
          '---',
          '隐藏 D3200 Bridge',
          '隐藏其他',
          '全部显示',
          '---',
          '退出 D3200 Bridge',
        ]);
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
    });

    test('the Window menu keeps 关闭窗口 first with the default ⌘W', () {
      final windowStart = xib.indexOf('systemMenu="window"');
      expect(windowStart, greaterThanOrEqualTo(0));
      final window = xib.substring(
        windowStart,
        xib.indexOf('</menu>', windowStart),
      );
      expect(itemTitles(window), <String>[
        '关闭窗口',
        '---',
        '最小化',
        '缩放',
        '---',
        '全部置于顶层',
      ]);

      final close = itemBlock('关闭窗口');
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
        itemBlock('关于 D3200 Bridge'),
        contains('selector="orderFrontStandardAboutPanel:"'),
      );
      expect(itemBlock('撤销'), contains('selector="undo:"'));
      expect(itemBlock('重做'), contains('selector="redo:"'));
      expect(itemBlock('全选'), contains('selector="selectAll:"'));
      expect(itemBlock('退出 D3200 Bridge'), contains('selector="terminate:"'));
      expect(itemBlock('隐藏其他'), contains('selector="hideOtherApplications:"'));
      expect(itemBlock('全部显示'), contains('selector="unhideAllApplications:"'));
      expect(itemBlock('关闭窗口'), contains('selector="closeMainWindow:"'));
      expect(itemBlock('关闭窗口'), contains('target="Voe-Tx-rLC"'));

      for (final entry in const <String, String>{
        '隐藏 D3200 Bridge': 'h',
        '隐藏其他': 'h',
        '退出 D3200 Bridge': 'q',
        '撤销': 'z',
        '重做': 'Z',
        '剪切': 'x',
        '拷贝': 'c',
        '粘贴': 'v',
        '粘贴并匹配样式': 'V',
        '全选': 'a',
        '查找下一个': 'g',
        '查找上一个': 'G',
        '使用所选内容查找': 'e',
        '跳到所选内容': 'j',
        '显示拼写和语法': ':',
        '立即检查文稿': ';',
        '进入全屏': 'f',
        '关闭窗口': 'w',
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
        itemBlock('查找并替换…'),
        contains('keyEquivalentModifierMask" option="YES" command="YES"'),
      );
      expect(
        itemBlock('粘贴并匹配样式'),
        contains('keyEquivalentModifierMask" option="YES" command="YES"'),
      );
      expect(
        itemBlock('隐藏其他'),
        contains('keyEquivalentModifierMask" option="YES" command="YES"'),
      );
      expect(
        itemBlock('进入全屏'),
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
      expect(fItems, <String>['进入全屏']);

      // The item that used to own ⌘F is gone entirely. The ⌘W close command
      // must survive the deletion, still wired to the AppDelegate.
      expect(xib, isNot(contains('title="查找…"')));
      final close = itemBlock('关闭窗口');
      expect(close, isNotNull);
      expect(close!, contains('keyEquivalent="w"'));
      expect(close, contains('selector="closeMainWindow:"'));
    });
  });

  group('sound settings deep link', () {
    final channelStart = windowSource.indexOf('final class AudioInputChannel');
    final channelSource =
        channelStart < 0 ? '' : windowSource.substring(channelStart);

    test('keeps the macOS 13 pane and falls back below macOS 13', () {
      expect(channelStart, isNonNegative);
      expect(
        channelSource,
        contains(
          'x-apple.systempreferences:com.apple.Sound-Settings.extension',
        ),
      );
      expect(
        channelSource,
        contains('x-apple.systempreferences:com.apple.preference.sound?input'),
        reason: 'macOS 12 has no Sound-Settings extension pane',
      );
      final usesRuntimeVersion = channelSource.contains(
        'ProcessInfo.processInfo.operatingSystemVersion.majorVersion',
      );
      final usesAvailability = channelSource.contains('#available(macOS 13');
      expect(
        usesRuntimeVersion || usesAvailability,
        isTrue,
        reason: 'the pane must follow the running macOS version',
      );
      expect(
        channelSource,
        contains('soundSettingsURL(macOSMajorVersion:'),
        reason: 'the version-to-pane mapping stays one pure function',
      );
    });

    test('the popover fallback reuses the same version-aware link', () {
      final fallback = slice(
        native,
        'private func openSoundInputSettings()',
        'private func selectProfile(',
      );
      expect(
        fallback,
        contains('soundSettingsURL('),
        reason: 'macOS 12 must not open an unavailable pane',
      );
      expect(
        fallback,
        isNot(contains('com.apple.Sound-Settings.extension')),
      );
    });
  });

  group('native copy and frozen labels', () {
    final popover = File('macos/Runner/MenuBar/MenuBarPopover.swift')
        .readAsStringSync();

    test('native frozen labels are byte-equal to the Dart snapshot', () {
      final connecting = RegExp(r'static let connecting = "([^"]+)"')
          .firstMatch(popover)!
          .group(1)!;
      final unknown = RegExp(r'static let takeStateUnknown = "([^"]+)"')
          .firstMatch(popover)!
          .group(1)!;
      expect(connecting, '正在连接…');
      expect(unknown, '录音状态待确认');
      expect(snapshotDart, contains("_connectingLabel = '$connecting';"));
      expect(
        snapshotDart,
        contains("if (takeStateUnknown) return '$unknown';"),
      );
    });

    test('the legacy menu and the popover share one transport wording', () {
      for (final title in const ['开始录音', '暂停录音', '继续录音', '结束录音']) {
        expect(
          native,
          contains('makeItem("$title"'),
          reason: 'legacy menu item $title',
        );
        expect(
          popover,
          contains('title: "$title"'),
          reason: 'popover row $title',
        );
      }
      expect(popover, contains('title: "取消自动开始"'));
      expect(popover, contains('title: "停止扫描"'));
      expect(popover, contains('title: "连接设备"'));
      expect(popover, contains('title: "更多…"'));
      expect(popover, contains('title: "打开工作台"'));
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
        '@objc private func quit()',
      );
      expect(alertBody, contains('alert.messageText = "确认解绑？"'));
      expect(alertBody, contains('解绑命令与飞书相同，payload 00。'));
      expect(alertBody, contains('解绑不会清空录音或恢复出厂。'));
      expect(alertBody, contains('成功后会断开连接。'));
      expect(alertBody, contains('解绑只移除本机的绑定记录，设备上的录音仍会保留。'));
      // 取消 is first and Escape, 解绑 is second and destructive, so
      // Return answers the alert with Cancel.
      expect(alertBody, contains('alert.addButton(withTitle: "取消")'));
      expect(alertBody, contains('alert.addButton(withTitle: "解绑")'));
      expect(
        alertBody.indexOf('alert.addButton(withTitle: "取消")'),
        lessThan(alertBody.indexOf('alert.addButton(withTitle: "解绑")')),
      );
      expect(
        alertBody,
        contains(r'alert.buttons.first?.keyEquivalent = "\u{1b}"'),
      );
      expect(
        alertBody,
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
      expect(native, contains('makeItem("断开连接", #selector(disconnectDevice))'));
      expect(native, contains('makeItem("绑定设备", #selector(bindDevice))'));
      expect(native, contains('makeItem("解绑设备…", #selector(unbindDevice))'));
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
      final popoverSource = File('macos/Runner/MenuBar/MenuBarPopover.swift')
          .readAsStringSync();
      final profileBody = slice(
        native,
        'private func makeAudioProfileMenu()',
        'private func makeConnectMenu()',
      );
      // The menu consumes the one shared option list instead of keeping a
      // second copy of the four (id, title) tuples.
      expect(profileBody, contains('MenuBarProfileOptions.all'));
      expect(profileBody, isNot(contains('("far", "远端")')));
      expect(profileBody, isNot(contains('("off", "原声")')));
      expect(profileBody, contains('NSMenuItem(title: "声场模式"'));
      expect(profileBody, contains('#selector(chooseAudioProfile(_:))'));
      expect(profileBody, contains('item.representedObject = '));
      expect(profileBody, contains('item.state = '));
      expect(profileBody, contains('profileItems['));

      // Exactly these four (id, title) tuples, in the settings-page order:
      // the bypass mode stays last so both surfaces agree on the segments.
      final options = slice(
        popoverSource,
        'enum MenuBarProfileOptions {',
        '\n}',
      );
      var lastId = -1;
      for (final tuple in const [
        ('far', '远端'),
        ('shirt', '衣领'),
        ('close', '贴嘴'),
        ('off', '原声'),
      ]) {
        expect(options, contains('id: "${tuple.$1}"'));
        expect(options, contains('title: "${tuple.$2}"'));
        final at = options.indexOf('"${tuple.$1}"');
        expect(at, greaterThan(lastId), reason: 'shared option order');
        lastId = at;
      }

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
        reason: 'macOS 12 has no assumeIsolated; the seam hops with Task',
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
        'private func updatePopoverContext()',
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

      final handler = slice(
        native,
        'private func handlePopoverAction(',
        '@objc private func connectBoundDevice()',
      );
      expect(handler, contains('case .setAudioProfile(let id):'));
      expect(handler, contains('applyAudioProfile(id)'));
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
        contains('let legacy = Self.readSecret(service: legacyService)'),
      );
      expect(getBody, contains('var migrated = Self.query(service: Self.service)'));
      expect(getBody, contains('migrated[kSecValueData as String] = data'));
      expect(getBody, contains('SecItemAdd(migrated as CFDictionary, nil)'));
      expect(
        getBody,
        contains('Self.reply(result, String(data: data, encoding: .utf8))'),
      );
      final deleteBody = slice(windowSource, 'case "delete":', 'default:');
      expect(deleteBody, contains('for legacyService in Self.legacyServices'));
    });
  });
}
