import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source-level contract for the compact menu bar popover.
///
/// AppKit/SwiftUI behavior (anchoring, transient dismissal, height
/// measurement) is covered by `macos/RunnerTests/`. These checks only pin the
/// shape that keeps the panel a native-menu-like list: one status header and
/// equal-height rows, with no secondary button hierarchy, pickers, footer
/// toolbar or keyboard shortcuts.
void main() {
  final popover = File('macos/Runner/MenuBar/MenuBarPopover.swift')
      .readAsStringSync();
  final appDelegate = File('macos/Runner/AppDelegate.swift').readAsStringSync();

  /// The `spec(for:)` switch arm for one row ID, from `case .<name>:` to the
  /// next case. Row order is *not* asserted here: `transportRowIDs` owns it and
  /// the native `MenuBarPopoverContextTests` asserts the ordered ID arrays.
  String specCase(String name) {
    final specStart = popover.indexOf(
      'private func spec(for id: MenuBarTransportRowID)',
    );
    if (specStart < 0) fail('MenuBarPopoverView has no spec(for:)');
    final start = popover.indexOf('case .$name:', specStart);
    if (start < 0) fail('spec(for:) has no .$name case');
    final next = RegExp(
      r'^\s{4}case \.',
      multiLine: true,
    ).firstMatch(popover.substring(start + 1));
    if (next == null) fail('.$name has no successor case');
    return popover.substring(start, start + 1 + next.start);
  }

  /// The SwiftUI `body`, where the transport rows are emitted.
  String bodySource() {
    final start = popover.indexOf('var body: some View {');
    final end = popover.indexOf('// MARK: Header', start);
    if (start < 0 || end < 0) fail('cannot locate the popover body');
    return popover.substring(start, end);
  }

  /// One Swift declaration, from `header` up to the next `end` anchor.
  String sourceBetween(String source, String header, String end) {
    final from = source.indexOf(header);
    if (from < 0) fail('missing anchor: $header');
    final to = source.indexOf(end, from + header.length);
    if (to < 0) fail('missing end anchor: $end');
    return source.substring(from, to);
  }

  /// `case` names inside one Swift enum, in declaration order. Parsing the
  /// enum body avoids matching same-named cases on other types (for example
  /// `MenuBarTransportRowID.connectDevice`).
  List<String> enumCases(String source, String header) =>
      RegExp(r'^\s*case (\w+)', multiLine: true)
          .allMatches(sourceBetween(source, header, '\n}'))
          .map((match) => match.group(1)!)
          .toList();

  /// `case .name:` arms of the AppDelegate's typed command switch.
  List<String> switchCases(String source) => RegExp(
    r'^\s*case \.(\w+):',
    multiLine: true,
  ).allMatches(source).map((match) => match.group(1)!).toList();

  group('compact popover shell', () {
    test('keeps the NSPopover controller and its dismissal rules', () {
      expect(
        popover,
        contains(
          'final class MenuBarPopoverController: NSObject, NSPopoverDelegate',
        ),
      );
      expect(popover, contains('let popover: NSPopover'));
      expect(popover, contains('NSHostingController<MenuBarPopoverView>'));
      expect(popover, contains('popover.behavior = .transient'));
      expect(popover, contains('popover.delegate = self'));
      expect(popover, contains('NSEvent.addLocalMonitorForEvents('));
      expect(popover, contains('.onExitCommand { onClose() }'));
      expect(
        popover,
        contains('static let reopenSuppressionInterval: TimeInterval = 0.2'),
      );
      expect(
        appDelegate,
        contains('popoverController?.update(context: context)'),
      );
    });

    test('uses the compact menu geometry', () {
      expect(popover, contains('static let width: CGFloat = 300'));
      expect(popover, contains('static let minHeight: CGFloat = 120'));
      expect(popover, contains('static let maxHeight: CGFloat = 360'));
      expect(popover, contains('static let headerHeight: CGFloat = 46'));
      expect(popover, contains('static let rowHeight: CGFloat = 30'));
      expect(popover, contains('static let rowInset: CGFloat = 8'));
      expect(popover, contains('view.fittingSize.height'));
      expect(popover, contains('static func clampedHeight(fitting: CGFloat)'));
    });
  });

  group('one row per action', () {
    test('transport rows render from the ordered row-ID contract', () {
      expect(popover, contains('private struct MenuBarRow: View'));
      expect(popover, contains('private struct MenuBarRowSpec'));
      expect(popover, contains('enum MenuBarTransportRowID: Equatable'));
      expect(popover, contains('var transportRowIDs: [MenuBarTransportRowID]'));
      // One transport render site for the ordered IDs, plus 更多… and
      // 打开工作台. The pre-B9 primary/secondary row builders are gone.
      expect('MenuBarRow('.allMatches(popover).length, 3);
      expect(popover, isNot(contains('primarySpec')));
      expect(popover, isNot(contains('secondaryRow')));

      final body = bodySource();
      expect(
        body,
        contains('ForEach(Array(context.transportRowIDs.enumerated())'),
        reason: 'the body must render the ordered row IDs',
      );
      expect('row(spec(for: id)'.allMatches(body).length, 1);
      expect(
        body,
        isNot(contains('transportSecondary')),
        reason: 'the legacy helper is not the view order source',
      );
      expect(popover, contains('"结束录音"'));
      expect(popover, contains('"开始录音"'));
      expect(popover, contains('"暂停录音"'));
      expect(popover, contains('"继续录音"'));
      expect(popover, contains('"更多…"'));
      expect(popover, contains('"打开工作台"'));
    });

    test('stop and pause labels stay mapped to their row IDs', () {
      final stop = specCase('stopRecording');
      expect(stop, contains('title: "结束录音"'));
      expect(stop, contains('action: .stopRecording'));
      final pause = specCase('pauseRecording');
      expect(pause, contains('title: "暂停录音"'));
      expect(pause, contains('action: .pauseRecording'));
    });

    test('popover copy keeps the compact command wording', () {
      for (final title in const [
        '结束录音',
        '开始录音',
        '暂停录音',
        '继续录音',
        '取消自动开始',
        '停止扫描',
        '连接设备',
        '请稍候',
        '录音状态待确认',
        '更多…',
        '打开工作台',
      ]) {
        expect(
          popover,
          contains('title: "$title"'),
          reason: 'popover row copy drifted: $title',
        );
      }
      expect(popover, contains('title: "连接 " + context.deviceTitle'));
      expect(popover, contains('title: "扫描附近设备"'));
    });

    test('a queued start replaces the start row with its cancel action', () {
      final queued = specCase('cancelQueuedStart');
      // No take exists, so the row reuses the stop command under the honest
      // label; `transportRowIDs` emits it instead of 开始录音.
      expect(queued, contains('title: "取消自动开始"'));
      expect(queued, contains('action: .stopRecording'));
      expect(queued, contains('enabled: context.canStop'));
      // The queued row replaces the start row, so 开始录音 stays one row.
      final start = specCase('startRecording');
      expect(start, contains('title: "开始录音"'));
      expect(start, contains('action: .startRecording'));
    });

    test('no old sections, footer toolbar or duplicate workbench entries', () {
      expect(popover, isNot(contains('soundField')));
      expect(popover, isNot(contains('connectionSection')));
      expect(popover, isNot(contains('errorBanner')));
      expect(popover, isNot(contains('private var footer')));
      expect(popover, isNot(contains('gearshape')));
      expect(popover, isNot(contains('⋯ 全部命令')));
    });
  });

  group('popover layout (rows, rules, buttons)', () {
    test(
      'error banner leads the transport and rows keep their fixed order',
      () {
        // Scope to the popover body: `MenuBarRow.body` and
        // `headerBatteryHelp.joined(separator:)` also live above this view.
        final bodyStart = popover.indexOf(
          'var body: some View {\n    VStack(spacing: 0) {',
        );
        expect(bodyStart, greaterThanOrEqualTo(0));
        final body = popover.substring(
          bodyStart,
          popover.indexOf('// MARK: Header', bodyStart),
        );
        final header = body.indexOf('header');
        final error = body.indexOf('if let errorText {');
        final firstRule = body.indexOf('separator');
        final transport = body.indexOf(
          'ForEach(Array(context.transportRowIDs.enumerated())',
        );
        final footerRule = body.indexOf('separator', firstRule + 1);
        final more = body.indexOf('moreRow');
        final workbench = body.indexOf('workbenchRow');

        expect(header, greaterThanOrEqualTo(0));
        expect(
          error,
          greaterThan(header),
          reason: 'the error banner sits directly under the header',
        );
        expect(
          firstRule,
          greaterThan(error),
          reason: 'the error banner renders above the transport rule',
        );
        expect(transport, greaterThan(firstRule));
        expect(footerRule, greaterThan(transport));
        expect(more, greaterThan(footerRule));
        expect(workbench, greaterThan(more));
        // 更多… and 打开工作台 are fixed footer rows, not part of the ForEach.
        expect(
          body.substring(workbench),
          isNot(contains('MenuBarRow(')),
          reason: '打开工作台 must be the last row',
        );
      },
    );

    test('row height, rule block and footer anchor use the pinned metrics', () {
      final body = bodySource();
      expect(
        body,
        contains(
          '.padding(.horizontal, MenuBarPopoverMetrics.horizontalPadding)',
        ),
      );
      expect(
        body,
        contains('.padding(.vertical, MenuBarPopoverMetrics.verticalPadding)'),
      );
      expect(body, contains('.frame(width: MenuBarPopoverMetrics.width)'));

      final header = sourceBetween(
        popover,
        'private var header: some View {',
        '// MARK: Action rows',
      );
      expect(
        header,
        contains('.padding(.horizontal, MenuBarPopoverMetrics.rowInset)'),
        reason: 'the header shares the 8 pt row inset',
      );

      final row = sourceBetween(
        popover,
        'private struct MenuBarRow: View {',
        "/// One action row's content",
      );
      expect(
        row,
        contains('.frame(height: MenuBarPopoverMetrics.rowHeight)'),
        reason: 'every action row is the same 30 pt row',
      );
      // The row inset may be spelled as the metric or as its literal value,
      // but it must resolve to the same 8 pt the header uses.
      final rowInset = RegExp(r'static let rowInset: CGFloat = ([0-9]+)')
          .firstMatch(popover)
          ?.group(1);
      expect(rowInset, '8');
      final literalInset = RegExp(r'\.padding\(\.horizontal, ([0-9]+)\)')
          .firstMatch(row)
          ?.group(1);
      expect(
        row.contains('.padding(.horizontal, MenuBarPopoverMetrics.rowInset)') ||
            literalInset == rowInset,
        isTrue,
        reason: 'action rows must use the same 8 pt inset as the header',
      );
      expect(row, contains('.frame(width: 18, height: 18)'));
      expect(row, contains('Text(detail)'));
      expect(row, contains('if showsChevron'));
      // Trailing values end at one content edge: Spacer, detail, chevron.
      final rowSpacer = row.indexOf('Spacer(minLength: 8)');
      final rowDetail = row.indexOf('if let detail');
      final rowChevron = row.indexOf('if showsChevron');
      expect(rowSpacer, greaterThanOrEqualTo(0));
      expect(rowDetail, greaterThan(rowSpacer));
      expect(rowChevron, greaterThan(rowDetail));
      expect(
        row,
        contains('.help(isEnabled ? title : title + "（当前不可用）")'),
        reason: 'a disabled row keeps its title in the tooltip',
      );
      expect(
        row,
        contains(
          '.accessibilityIdentifier(identifier ?? "menubar.popover.row")',
        ),
      );

      final more = sourceBetween(
        popover,
        'private var moreRow: some View {',
        'private var workbenchRow: some View {',
      );
      expect(more, contains('title: "更多…"'));
      expect(more, contains('showsChevron: true'));
      expect(more, contains('"menubar.popover.more"'));

      final workbench = sourceBetween(
        popover,
        'private var workbenchRow: some View {',
        '// MARK: Error',
      );
      expect(workbench, contains('title: "打开工作台"'));
      expect(workbench, contains('"menubar.popover.workbench"'));

      final error = sourceBetween(
        popover,
        'private func errorRow(_ text: String) -> some View {',
        'private var separator: some View {',
      );
      expect(error, contains('.lineLimit(2)'));
      expect(
        error,
        contains('.foregroundColor(MenuBarPalette.warningText)'),
        reason: 'the error banner uses the readable warning ink',
      );
      expect(
        error,
        contains('MenuBarPalette.warning.opacity(0.1)'),
        reason: 'a 10% warning wash separates the banner from action rows',
      );
      expect(error, contains('.help(text)'));
      expect(error, contains('"错误：" + text + "，打开工作台查看"'));

      final separator = popover.substring(
        popover.indexOf('private var separator: some View {'),
      );
      expect(
        separator,
        contains('.frame(height: MenuBarPopoverMetrics.separatorHeight)'),
      );
      expect(separator, contains('.padding(.vertical, 5)'));

      expect(popover, contains('"menubar.popover.transport.primary"'));
      expect(popover, contains('"menubar.popover.transport.secondary"'));
      expect(popover, contains('index == 0'));
    });

    test('the single error row is the only bridge surface', () {
      final body = bodySource();
      // Bridge health must reuse `error`; a dedicated bridge row or native
      // field would break the 25-key snapshot contract and the row budget.
      expect('if let errorText {'.allMatches(body).length, 1);
      expect('errorRow(errorText)'.allMatches(body).length, 1);
      expect(
        body.toLowerCase(),
        isNot(contains('bridge')),
        reason: 'the bridge is explained through the existing error row',
      );
      expect(popover, isNot(contains('menubar.popover.bridge')));
      expect(popover, contains('context.error'));

      expect('private func errorRow('.allMatches(popover).length, 1);
      final error = sourceBetween(
        popover,
        'private func errorRow(_ text: String) -> some View {',
        'private var separator: some View {',
      );
      expect(error, contains('.lineLimit(2)'));
      expect(error, contains('.help(text)'));
      expect(
        error,
        contains('"错误：" + text + "，打开工作台查看"'),
        reason: 'VoiceOver must read the whole reason and next step',
      );
    });

    test('long header text truncates instead of growing the 46 pt header', () {
      final header = sourceBetween(
        popover,
        'private var header: some View {',
        '// MARK: Action rows',
      );
      expect(
        header,
        contains('.frame(height: MenuBarPopoverMetrics.headerHeight)'),
      );
      expect(header, contains('.accessibilityElement(children: .ignore)'));
      expect(
        header,
        contains('.accessibilityLabel(context.accessibilityLabel)'),
      );
      // VP-31: the battery shares the device-title baseline instead of
      // floating between the two header lines.
      final titleRow = header.indexOf('HStack(alignment: .firstTextBaseline');
      final stateRow = header.indexOf('HStack(spacing: 4)');
      final battery = header.indexOf('if let battery = headerBatteryText');
      expect(titleRow, greaterThanOrEqualTo(0));
      expect(stateRow, greaterThan(titleRow));
      expect(
        battery,
        greaterThan(titleRow),
        reason: 'the battery lives in the title HStack',
      );
      expect(
        battery,
        lessThan(stateRow),
        reason: 'the battery must not sit on the state line',
      );
      final headerSpacer = header.indexOf('Spacer(minLength: 8)');
      expect(
        headerSpacer,
        greaterThan(titleRow),
        reason: 'the title HStack pushes the battery to the right edge',
      );
      expect(headerSpacer, lessThan(battery));
      expect(
        header,
        contains('.frame(maxWidth: .infinity, alignment: .leading)'),
      );
      expect(
        '.lineLimit(1)'.allMatches(header).length,
        4,
        reason: 'device name, state, detail and battery are one line each',
      );
      expect(
        '.truncationMode(.tail)'.allMatches(header).length,
        2,
        reason: 'the device name and the detail truncate at the tail',
      );
    });
  });

  group('no keyboard shortcuts', () {
    test('popover has no key equivalent or auto-focused primary action', () {
      expect(popover, isNot(contains('keyboardShortcut')));
      expect(popover, isNot(contains('@FocusState')));
      expect(popover, isNot(contains('focus = .primaryAction')));
    });

    test('no macOS source registers an app key equivalent', () {
      final macos = Directory('macos/Runner')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.swift'))
          .map((file) => file.readAsStringSync())
          .join('\n');
      expect(macos, isNot(contains('keyboardShortcut')));
      expect(macos, isNot(contains('RegisterEventHotKey')));
      expect(macos, isNot(contains('addGlobalMonitorForEvents')));
    });

    test('Dart lib has no app-level keyboard handlers or chords', () {
      // Scan the whole library, not only lib/ui: the removed
      // RecordingShortcutService lived in lib/platform and was initialized
      // from lib/main.dart, which the old lib/ui-only scan could not see.
      final dart = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .map((file) => file.readAsStringSync())
          .join('\n');
      expect(dart, isNot(contains('HardwareKeyboard.instance.addHandler')));
      expect(dart, isNot(contains('keyboardShortcut')));
      expect(
        dart,
        isNot(contains('SingleActivator(LogicalKeyboardKey.metaLeft')),
      );
      expect(dart, isNot(contains('LogicalKeyboardKey.digit')));
      expect(dart, isNot(contains('LogicalKeyboardKey.keyR')));
      expect(dart, isNot(contains('LogicalKeyboardKey.keyF')));
      expect(dart, isNot(contains('LogicalKeyboardKey.keyA')));
    });
  });

  group('state model stays single-source', () {
    test('presentation state, dot and transport order are derived once', () {
      expect(
        popover,
        contains('var presentationState: MenuBarPopoverPresentationState'),
      );
      expect(popover, contains('var statusDot: MenuBarPopoverStatusDot'));
      expect(popover, contains('var transportRowIDs: [MenuBarTransportRowID]'));
      // The B8 absence guards live in the "B8 removed code stays removed"
      // group below; this test only pins the single derivation owner.
      expect(popover, contains('if recording { return .recording }'));
    });

    test('frozen connecting/unknown labels keep one owner', () {
      expect(popover, contains('static let connecting = "正在连接…"'));
      expect(popover, contains('static let takeStateUnknown = "录音状态待确认"'));
    });

    test('VoiceOver hears the second state line', () {
      final label = popover.substring(
        popover.indexOf('var accessibilityLabel: String {'),
        popover.indexOf('/// Holds the live AppKit view'),
      );
      // B4: an offline export keeps 「未连接」 as the state line, so omitting
      // the detail would announce only 「未连接」 and hide the running export.
      expect(label, contains('if let status = displayStatus'));
      expect(label, contains('parts.append(status)'));
      expect(label, contains('parts.append("麦克风 \\(micBattery)%")'));
    });
  });

  group('semantic text palette (CP-65)', () {
    test('header, rows and error text use the contrast palette', () {
      // Internal (not private) so RunnerTests can resolve it per appearance.
      expect(popover, contains('enum MenuBarPalette {'));
      expect(popover, isNot(contains('private enum MenuBarPalette')));
      for (final token in const [
        'textSecondaryColor',
        'textMutedColor',
        'warningTextColor',
        'textDisabled',
      ]) {
        expect(
          popover,
          contains('static let $token'),
          reason: 'MenuBarPalette must expose $token',
        );
      }
      expect(popover, contains('private static func appearanceResolved('));
      expect(
        popover,
        contains('appearance.bestMatch(from: [.aqua, .darkAqua])'),
      );
      expect(popover, contains('? dark : light'));

      final header = sourceBetween(
        popover,
        'private var header: some View {',
        '// MARK: Action rows',
      );
      // The state name is secondary text except for the warning dot state.
      expect(header, contains('? MenuBarPalette.warningText'));
      expect(header, contains(': MenuBarPalette.textSecondary'));
      expect(
        '.foregroundColor(MenuBarPalette.textSecondary)'
            .allMatches(header)
            .length,
        1,
        reason: 'the battery uses the secondary text colour',
      );
      expect(
        '.foregroundColor(MenuBarPalette.textMuted)'.allMatches(header).length,
        2,
        reason: 'the 「·」 and the detail line use the muted text colour',
      );
      expect(header, isNot(contains('Color.secondary')));
      expect(header, isNot(contains('tertiaryLabelColor')));

      final row = sourceBetween(
        popover,
        'private struct MenuBarRow: View {',
        "/// One action row's content",
      );
      expect(
        row,
        contains('isEnabled ? Color.primary : MenuBarPalette.textDisabled'),
      );
      expect(
        row,
        contains('guard isEnabled else { return MenuBarPalette.textDisabled }'),
      );
      // VP-33: action-less rows are read-only status, not disabled commands.
      expect(row, contains('if action == nil {'));
      expect(row, contains('return MenuBarPalette.textSecondary'));
      expect(row, contains('return tint ?? MenuBarPalette.textMuted'));
      expect(
        '.foregroundColor(MenuBarPalette.textMuted)'.allMatches(row).length,
        2,
        reason: 'row detail and chevron use the muted text colour',
      );

      final error = sourceBetween(
        popover,
        'private func errorRow(_ text: String) -> some View {',
        'private var separator: some View {',
      );
      expect(error, contains('.foregroundColor(MenuBarPalette.warningText)'));
      expect(
        error,
        isNot(contains('.foregroundColor(MenuBarPalette.textSecondary)')),
        reason: 'the error banner must not fall back to muted body text',
      );
      expect(error, contains('.foregroundColor(MenuBarPalette.textMuted)'));
      expect(error, isNot(contains('Color.secondary')));

      // textDisabled is only the disabled branch; Color.secondary survives
      // only on the two graphic sites (row tint fallback and idle symbol).
      expect(
        'MenuBarPalette.textDisabled'.allMatches(popover).length,
        2,
        reason: 'disabled text and disabled icon only',
      );
      expect(
        'Color.secondary'.allMatches(popover).length,
        2,
        reason: 'iconColor tint fallback + idle stateSymbolColor only',
      );
    });
  });

  group('state detail de-duplication (CP-69)', () {
    test('a repeated state prefix is stripped before the header renders', () {
      final statusSource = sourceBetween(
        popover,
        'var displayStatus: String? {',
        '/// Unknown while connected reads',
      );
      expect(statusSource, contains('detail != displayStateLabel'));
      expect(statusSource, contains('base.hasSuffix("…")'));
      expect(statusSource, contains('base.removeLast()'));
      expect(statusSource, contains('detail.hasPrefix(base)'));
      expect(
        statusSource,
        contains('next.isWhitespace || Self.statusSeparators.contains(next)'),
      );
      expect(statusSource, contains('let stripped = rest.drop(while:'));
      expect(
        statusSource,
        contains('return stripped.isEmpty ? nil : String(stripped)'),
      );

      final separators = sourceBetween(
        popover,
        'private static let statusSeparators: Set<Character> = [',
        ']',
      );
      for (final separator in const ['，', ',', '、', '：', ':', '·']) {
        expect(
          separators,
          contains('"$separator"'),
          reason: 'header stripping must know the $separator separator',
        );
      }
    });

    test(
      'the Dart snapshot composes the paused and queued lines it strips',
      () {
        final snapshot = File('lib/state/menu_bar_snapshot.dart')
            .readAsStringSync();
        expect(snapshot, contains("if (paused) return '已暂停，设备仍保留本次录音';"));
        expect(snapshot, contains("if (startQueued) return '正在保存上一段，将自动开始';"));
        expect(
          snapshot,
          contains("if (paused) return '已暂停';"),
          reason: 'the state line stays the bare label that gets stripped',
        );
      },
    );
  });

  group('header accessibility (CP-70)', () {
    test('box battery is announced while the visible segment is a tooltip', () {
      final label = sourceBetween(
        popover,
        'var accessibilityLabel: String {',
        '/// Holds the live AppKit view',
      );
      expect(label, contains('if let micBattery {'));
      expect(label, contains('parts.append("麦克风 \\(micBattery)%")'));
      expect(label, contains('if let boxBattery {'));
      expect(label, contains(r'parts.append("充电盒 \(boxBattery)%")'));

      final headerBatteryText = sourceBetween(
        popover,
        'private var headerBatteryText: String? {',
        'private var headerBatteryHelp: String {',
      );
      expect(
        headerBatteryText,
        contains('return context.micBatteryText'),
        reason: 'the 300 pt header shows one percentage only',
      );
      expect(
        headerBatteryText,
        isNot(contains('boxBatteryText')),
        reason: 'the box percentage belongs to the tooltip/AX label',
      );

      final headerBatteryHelp = sourceBetween(
        popover,
        'private var headerBatteryHelp: String {',
        'var body: some View {',
      );
      expect(headerBatteryHelp, contains('context.boxBatteryText'));
      expect(headerBatteryHelp, contains(r'parts.append("充电盒 \(box)")'));
    });
  });

  group('B8 removed code stays removed', () {
    const liveCommands = <String>[
      'startRecording',
      'pauseRecording',
      'resumeRecording',
      'stopRecording',
      'startScan',
      'stopScan',
      'connectBoundDevice',
    ];

    test('the popover action enum is exactly the seven live commands', () {
      // B8 deleted the five cases that had no sender. Parse the enum body so
      // the surviving `MenuBarTransportRowID.connectDevice` row ID can never
      // mask a re-added `MenuBarPopoverAction.connectDevice(String)`.
      final commands = enumCases(
        popover,
        'enum MenuBarPopoverAction: Equatable {',
      );
      expect(commands, liveCommands);
      for (final removed in const [
        'disconnectDevice',
        'bindDevice',
        'unbindDevice',
        'connectDevice',
        'setAudioProfile',
      ]) {
        expect(
          commands,
          isNot(contains(removed)),
          reason: 'MenuBarPopoverAction.$removed has no sender after B8',
        );
      }
    });

    test('the AppDelegate switch maps exactly those seven commands', () {
      final handler = sourceBetween(
        appDelegate,
        'private func handlePopoverAction(',
        '@objc private func connectBoundDevice()',
      );
      expect(switchCases(handler), liveCommands);
      expect(
        handler,
        isNot(contains('default:')),
        reason: 'a default arm would hide a future enum case',
      );
      expect(handler, isNot(contains('presentUnbindConfirmationForPopover')));
    });

    test('the test-only secondary row helper and its enum are gone', () {
      // These were consumed only by tests; a positive "symbol exists" guard
      // here would keep dead code alive, so both checks are negative.
      expect(popover, isNot(contains('MenuBarPopoverSecondaryAction')));
      expect(popover, isNot(contains('transportSecondary')));
    });

    test('the popover has no unbind sheet state or callback', () {
      for (final symbol in const [
        'onUnbind',
        'isUnbindSheetPresented',
        'setUnbindSheetPresented',
        'unbindSheet',
      ]) {
        expect(
          popover,
          isNot(contains(symbol)),
          reason: '$symbol was B8 dead code',
        );
        expect(
          appDelegate,
          isNot(contains(symbol)),
          reason: '$symbol was B8 dead code',
        );
      }
      expect(
        appDelegate,
        isNot(contains('presentUnbindConfirmationForPopover')),
      );
    });

    test('dispatch is a thin forwarder with no unbind special case', () {
      final dispatch = sourceBetween(
        popover,
        'private func dispatch(_ action: MenuBarPopoverAction) {',
        '/// Left-click entry point.',
      );
      expect(dispatch, contains('onAction?(action)'));
      expect(dispatch, isNot(contains('unbindDevice')));
      expect(dispatch, isNot(contains('switch')));
      expect(
        dispatch,
        isNot(contains('close(')),
        reason: 'the controller must not special-case any command',
      );
    });

    test('the popover mirrors the snapshot without adding a key', () {
      // B8 changed no channel payload: the frozen 25-key JSON stays owned by
      // MenuBarSnapshot.toJson and the popover reads no SnapshotKey at all.
      expect(popover, isNot(contains('SnapshotKey')));
    });
  });

  group('B3 single saving copy', () {
    /// The `.wait` row arm is the only busy representation; the branch order
    /// that used to live here is now owned by `transportRowIDs` and asserted
    /// natively.
    String busyRow() => specCase('wait');

    test(
      'the busy primary row is a disabled spinner, not an operation label',
      () {
        final row = busyRow();
        expect(row, contains('icon: "hourglass"'));
        expect(row, contains('title: "请稍候"'));
        expect(row, contains('action: nil'));
        expect(row, contains('enabled: false'));
        expect(row, contains('progress: true'));
        // The operation name is owned by Dart `stateLabel`/`status`; repeating
        // any busy kind here would be the third copy B3 removes.
        expect(row, isNot(contains('正在保存')));
        expect(row, isNot(contains('正在处理')));
        expect(
          RegExp(r'正在(连接|同步|导出|下载|删除|保存|处理)').hasMatch(row),
          isFalse,
          reason: 'the primary row must not repeat a busy operation label',
        );
      },
    );

    test('the popover holds exactly one 请稍候 and no hard-coded save label', () {
      expect('请稍候'.allMatches(popover).length, 1);
      expect(
        popover,
        isNot(contains('正在保存')),
        reason: 'save wording belongs to the Dart snapshot, not the row',
      );
    });

    test('progress rows still render the native spinner', () {
      expect(popover, contains('if showsProgress {'));
      expect(popover, contains('ProgressView()'));
      expect(popover, contains('showsProgress: spec.progress'));
    });

    test('the header renders one state line and drops an identical detail', () {
      expect('Text(context.displayStateLabel)'.allMatches(popover).length, 1);
      final contextSource = popover.substring(
        popover.indexOf('var displayStatus: String?'),
      );
      expect(contextSource, contains('detail != displayStateLabel'));
      expect(popover, contains('if let status = context.displayStatus'));
    });
  });
}
