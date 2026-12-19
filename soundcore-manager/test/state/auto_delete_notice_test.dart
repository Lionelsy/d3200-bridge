// One-time disclosure for the already-shipped 「用完删除设备录音」 setting.
//
// The banner is UI-only: it must appear once while the setting is on and has
// not been dismissed, stay hidden otherwise, and never become an input to the
// device-delete policy. Controller tests use the real settings store in a
// per-file temp root; widget tests inject a controller whose notice state is
// explicit, so no FakeAsync/real-IO race is involved in layout assertions.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/home/auto_delete_notice.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;
late Directory _settingsDir;
late File _settingsFile;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('b12_notice_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'b12_notice_settings_',
    );
    _settingsFile = File(p.join(_settingsDir.path, 'app_settings.json'));
    AppSettingsStore.debugFileOverride = _settingsFile;
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    if (await _settingsFile.exists()) await _settingsFile.delete();
  });

  tearDownAll(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  // ── controller state machine ──────────────────────────────────────────

  group('RecorderController notice state', () {
    test('hides until settings load, then shows an unseen notice', () async {
      await _seed(const AppSettings(autoRealtime: false));
      final c = _controller();
      addTearDown(c.dispose);

      expect(
        c.shouldShowAutoDeleteNotice,
        isFalse,
        reason: 'the persisted flag has not been read yet',
      );
      expect(
        c.autoRealtime,
        isTrue,
        reason: 'constructor defaults must not be confused with a loaded file',
      );

      await _waitForLoad(c);
      expect(c.autoDeleteDeviceRecordings, isTrue);
      expect(c.shouldShowAutoDeleteNotice, isTrue);
    });

    test(
      'ack hides it, persists the flag, and leaves delete state alone',
      () async {
        await _seed(const AppSettings(autoRealtime: false));
        final c = _controller();
        addTearDown(c.dispose);
        await _waitForLoad(c);
        expect(c.shouldShowAutoDeleteNotice, isTrue);

        final pendingBefore = c.pendingDeviceDeleteCount;
        final statusBefore = c.deviceDeleteStatusForFileId(42);
        final autoDeleteBefore = c.autoDeleteDeviceRecordings;

        c.acknowledgeAutoDeleteNotice();

        expect(c.shouldShowAutoDeleteNotice, isFalse);
        expect(c.autoDeleteDeviceRecordings, autoDeleteBefore);
        expect(c.pendingDeviceDeleteCount, pendingBefore);
        expect(c.deviceDeleteStatusForFileId(42), statusBefore);

        await AppSettingsStore.debugDrainPendingWrites();
        final saved = await AppSettingsStore.load();
        expect(saved.autoDeleteNoticeSeen, isTrue);
        expect(saved.autoDeleteDeviceRecordings, isTrue);
        expect(saved.pendingDeviceDeletes, isEmpty);

        // A duplicate acknowledgement has no visible effect and must not error.
        c.acknowledgeAutoDeleteNotice();
        expect(c.shouldShowAutoDeleteNotice, isFalse);
      },
    );

    test('later settings saves keep the dismissed flag', () async {
      await _seed(const AppSettings(autoRealtime: false));
      final c = _controller();
      addTearDown(c.dispose);
      await _waitForLoad(c);
      c.acknowledgeAutoDeleteNotice();
      await AppSettingsStore.debugDrainPendingWrites();

      c.setAudioProfile(AudioProfile.close);
      c.setAutoRealtime(true);

      // Both setters persist through the same `_persistSettings`; the final
      // file must still carry the dismissal.
      await _untilAsync(() async {
        final json = await _settingsJson();
        return json['audioProfile'] == 'close' &&
            json['autoDeleteNoticeSeen'] == true;
      }, reason: 'both later saves landed');

      expect(c.shouldShowAutoDeleteNotice, isFalse);
      expect(c.autoDeleteDeviceRecordings, isTrue);
    });

    test('re-enabling auto-delete after dismissal stays quiet', () async {
      await _seed(const AppSettings(autoRealtime: false));
      final c = _controller();
      addTearDown(c.dispose);
      await _waitForLoad(c);
      c.acknowledgeAutoDeleteNotice();
      await AppSettingsStore.debugDrainPendingWrites();

      c.setAutoDeleteDeviceRecordings(false);
      expect(c.shouldShowAutoDeleteNotice, isFalse);
      c.setAutoDeleteDeviceRecordings(true);

      expect(
        c.shouldShowAutoDeleteNotice,
        isFalse,
        reason: 'the dismissal is permanent; only an unseen notice returns',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await AppSettingsStore.debugDrainPendingWrites();
      final saved = await AppSettingsStore.load();
      expect(saved.autoDeleteNoticeSeen, isTrue);
      expect(saved.autoDeleteDeviceRecordings, isTrue);
    });

    test('a dismissed notice stays hidden across a restart', () async {
      await _seed(const AppSettings(autoRealtime: false));
      final first = _controller();
      await _waitForLoad(first);
      first.acknowledgeAutoDeleteNotice();
      await AppSettingsStore.debugDrainPendingWrites();
      first.dispose();

      final second = _controller();
      addTearDown(second.dispose);
      expect(
        second.shouldShowAutoDeleteNotice,
        isFalse,
        reason: 'still loading; a default must not show the card early',
      );
      await _waitForLoad(second);

      expect(second.autoDeleteDeviceRecordings, isTrue);
      expect(second.shouldShowAutoDeleteNotice, isFalse);
    });

    test(
      'auto-delete off hides it; re-enabling re-exposes it until ack',
      () async {
        await _seed(
          const AppSettings(
            autoRealtime: false,
            autoDeleteDeviceRecordings: false,
          ),
        );
        final c = _controller();
        addTearDown(c.dispose);
        await _waitForLoad(c);

        expect(c.autoDeleteDeviceRecordings, isFalse);
        expect(c.shouldShowAutoDeleteNotice, isFalse);

        // Acknowledgement while the setting is off is a no-op: it must not
        // pre-dismiss the disclosure for a later re-enable.
        c.acknowledgeAutoDeleteNotice();
        await AppSettingsStore.debugDrainPendingWrites();
        expect(
          (await _settingsJson()).containsKey('autoDeleteNoticeSeen'),
          isFalse,
        );

        c.setAutoDeleteDeviceRecordings(true);
        expect(c.shouldShowAutoDeleteNotice, isTrue);

        c.acknowledgeAutoDeleteNotice();
        expect(c.shouldShowAutoDeleteNotice, isFalse);
        await AppSettingsStore.debugDrainPendingWrites();
        final saved = await AppSettingsStore.load();
        expect(saved.autoDeleteDeviceRecordings, isTrue);
        expect(saved.autoDeleteNoticeSeen, isTrue);
      },
    );

    test('a corrupt settings file never counts as "notice seen"', () async {
      const raw =
          '{"autoDeleteDeviceRecordings":true,'
          '"autoDeleteNoticeSeen":true,';
      await _settingsFile.writeAsString(raw);

      final c = _controller();
      addTearDown(c.dispose);
      await _until(
        () => !c.autoDeleteDeviceRecordings,
        reason: 'the corrupt load fails closed for auto-delete',
      );

      expect(
        c.shouldShowAutoDeleteNotice,
        isFalse,
        reason: 'auto-delete is off after fail-closed',
      );
      expect(await _settingsFile.readAsString(), raw);

      // Re-enabling proves the damaged `true` was not adopted as "seen".
      c.setAutoDeleteDeviceRecordings(true);
      expect(c.shouldShowAutoDeleteNotice, isTrue);

      c.acknowledgeAutoDeleteNotice();
      await AppSettingsStore.debugDrainPendingWrites();
      final saved = await AppSettingsStore.load();
      expect(saved.autoDeleteNoticeSeen, isTrue);
      expect(saved.autoDeleteDeviceRecordings, isTrue);
    });

    test(
      'loadPersistedState:false neither shows nor writes the flag',
      () async {
        await _seed(const AppSettings());
        final c = RecorderController(loadPersistedState: false);
        addTearDown(c.dispose);

        expect(c.autoDeleteDeviceRecordings, isTrue);
        expect(c.shouldShowAutoDeleteNotice, isFalse);

        c.acknowledgeAutoDeleteNotice();
        expect(c.shouldShowAutoDeleteNotice, isFalse);

        c.setAutoDeleteDeviceRecordings(false);
        // `_persistSettings` queues the save after awaiting the (already
        // complete) load future, i.e. in a microtask.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await AppSettingsStore.debugDrainPendingWrites();

        final saved = await AppSettingsStore.load();
        expect(saved.autoDeleteDeviceRecordings, isFalse);
        expect(
          saved.toJson().containsKey('autoDeleteNoticeSeen'),
          isFalse,
          reason: 'an unloaded controller must never stamp the notice as seen',
        );
      },
    );

    test('a pre-load save keeps a persisted dismissal', () async {
      // Raw, non-pretty JSON so the early save's rewrite is observable even
      // though the load overwrites the profile with the persisted value.
      await _settingsFile.writeAsString(
        '{"autoRealtime":false,"autoDeleteNoticeSeen":true}',
      );
      final c = _controller();
      addTearDown(c.dispose);

      // Menu-bar profile changes can land before the settings load resolves.
      c.setAudioProfile(AudioProfile.close);

      await _untilAsync(
        () async => (await _settingsFile.readAsString()).contains('\n'),
        reason: 'the early save completed after the load',
      );

      final json = await _settingsJson();
      expect(json['autoDeleteNoticeSeen'], isTrue);
      expect(c.shouldShowAutoDeleteNotice, isFalse);
    });

    test('a pre-load save cannot mark an unseen notice as seen', () async {
      await _settingsFile.writeAsString('{"autoRealtime":false}');
      final c = _controller();
      addTearDown(c.dispose);

      c.setAudioProfile(AudioProfile.close);

      await _waitForLoad(c);
      await _untilAsync(
        () async => (await _settingsFile.readAsString()).contains('\n'),
        reason: 'the early save completed after the load',
      );

      expect(
        (await _settingsJson()).containsKey('autoDeleteNoticeSeen'),
        isFalse,
      );
      expect(c.shouldShowAutoDeleteNotice, isTrue);
    });
  });

  // ── policy surface stays closed ───────────────────────────────────────

  group('delete policy surface', () {
    test('DeviceDeleteFacts has no notice input', () {
      final source = File('lib/state/device_delete_policy.dart')
          .readAsStringSync();
      expect(source, isNot(contains('autoDeleteNotice')));
      expect(source.toLowerCase(), isNot(contains('noticeseen')));

      final block = _classBlock(source, 'DeviceDeleteFacts');
      final start = block.indexOf('const DeviceDeleteFacts(');
      expect(start, greaterThanOrEqualTo(0));
      final end = block.indexOf('});', start);
      expect(end, greaterThan(start));
      final params = RegExp(r'this\.(\w+)')
          .allMatches(block.substring(start, end))
          .map((m) => m.group(1)!)
          .toSet();

      expect(params, {
        'autoDeleteEnabled',
        'hasAppTake',
        'appStopRequested',
        'takePaused',
        'takeInterrupted',
        'takeFileId',
        'finalFileId',
        'bytesReceived',
        'sequenceGaps',
        'resumedSession',
        'integritySuspect',
        'opusExists',
        'opusLength',
        'devicePayloadBytes',
        'currentlyRecording',
        'realtimeActive',
        'fileIdWasPreExisting',
        'identityUnproven',
      });
      expect(params, isNot(contains('autoDeleteNoticeSeen')));
    });

    test('acknowledging the notice touches no delete entry point', () {
      final source = _readControllerSource();
      final body = _methodBody(source, 'void acknowledgeAutoDeleteNotice()');

      expect(body, contains('_autoDeleteNoticeSeen = true'));
      expect(body, contains('_persistSettings()'));
      for (final forbidden in const [
        'setAutoDeleteDeviceRecordings',
        '_pendingDeviceDeletes',
        '_offlineDeleteClaims',
        '_deviceDeleteStatuses',
        '_flushPendingDeviceDeletes',
        'DeviceDeletePolicy',
        'writeCommand',
      ]) {
        expect(
          body,
          isNot(contains(forbidden)),
          reason: 'the disclosure ack must not reach $forbidden',
        );
      }
    });
  });

  // ── banner widget contract ────────────────────────────────────────────

  group('AutoDeleteNoticeBanner', () {
    test('product copy states the exact delete scope and how to opt out', () {
      expect(AutoDeleteNoticeBanner.title, '用完删除设备录音（已开启）');
      expect(AutoDeleteNoticeBanner.summary, '仅 App 开始并正常结束、本地副本完整时删除；其余保留。');
      expect(
        AutoDeleteNoticeBanner.summary.length,
        lessThan(AutoDeleteNoticeBanner.message.length),
        reason: 'the header keeps a summary; 详情 owns the full disclosure',
      );
      expect(
        AutoDeleteNoticeBanner.message,
        contains('仅当本次录音由本 App 开始并正常结束、且 Mac 本地副本完整校验通过时'),
      );
      expect(
        AutoDeleteNoticeBanner.message,
        contains('设备按键开始的录音、暂停过或断连过的录音一律保留；Mac 副本和文字稿始终保留。'),
      );
      expect(
        AutoDeleteNoticeBanner.message,
        contains('可在「设置 → 录音保留」关闭该功能；关闭这张卡片后不再提示。'),
      );
      expect(AutoDeleteNoticeBanner.message, contains('这是已有设置，不是本次更新新增的删除行为'));
    });

    testWidgets('summary renders in Home and 详情 opens the full copy', (
      tester,
    ) async {
      final c = _NoticeBannerController();
      addTearDown(c.dispose);
      await _pumpHome(tester, c, const Size(800, 700));

      final banner = find.byKey(const ValueKey('auto-delete-notice'));
      expect(banner, findsOneWidget);
      expect(find.text(AutoDeleteNoticeBanner.title), findsOneWidget);
      expect(find.text(AutoDeleteNoticeBanner.summary), findsOneWidget);
      // The three-paragraph disclosure no longer lives in the bounded header.
      expect(find.text(AutoDeleteNoticeBanner.message), findsNothing);
      expect(
        tester.widget<InlineBanner>(find.byType(InlineBanner)),
        isA<InlineBanner>()
            .having((b) => b.maxLines, 'maxLines', 2)
            .having((b) => b.onDetails, 'onDetails', isNotNull)
            .having((b) => b.liveRegion, 'liveRegion', isFalse)
            .having((b) => b.color, 'color', AppColors.accent),
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('files-header-scroll')),
          matching: banner,
        ),
        findsOneWidget,
        reason: 'the card belongs to the scrollable files header',
      );

      // 详情 is the only way to read the full policy text; it opens bounded
      // and scrollable instead of expanding the card.
      await tester.tap(find.text('详情'));
      await tester.pumpAndSettle();
      final details = find.byKey(const ValueKey('auto-delete-notice-details'));
      expect(details, findsOneWidget);
      final text = tester.widget<SelectableText>(details);
      expect(text.data, AutoDeleteNoticeBanner.message);
      expect(text.maxLines, isNull);
      expect(
        find.byKey(const ValueKey('auto-delete-notice-details-scroll')),
        findsOneWidget,
      );
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(details, findsNothing);

      await tester.tap(find.byTooltip('关闭'));
      await tester.pump();

      expect(c.ackCalls, 1);
      expect(c.shouldShowAutoDeleteNotice, isFalse);
      expect(banner, findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the full disclosure scrolls inside the details dialog at 320 '
        '@2x', (tester) async {
      final c = _NoticeBannerController();
      addTearDown(c.dispose);
      await _pumpHome(tester, c, const Size(320, 740), scale: 2);

      expect(find.text(AutoDeleteNoticeBanner.message), findsNothing);

      await tester.tap(find.text('详情'));
      await tester.pumpAndSettle();

      final scroll = find.byKey(
        const ValueKey('auto-delete-notice-details-scroll'),
      );
      expect(scroll, findsOneWidget);
      final scrollable = find
          .descendant(of: scroll, matching: find.byType(Scrollable))
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      // 320 pt at 2x cannot fit all three paragraphs; the dialog must scroll
      // rather than clip the disclosure.
      expect(position.viewportDimension, greaterThan(0));
      expect(position.maxScrollExtent, greaterThan(0));

      await tester.drag(scroll, const Offset(0, -120));
      await tester.pump();
      expect(position.pixels, greaterThan(0));
      expect(tester.takeException(), isNull);
    });

    testWidgets('does not render when the controller hides it', (tester) async {
      final c = _NoticeBannerController(noticeVisible: false);
      addTearDown(c.dispose);
      await _pumpHome(tester, c, const Size(800, 700));

      expect(find.byKey(const ValueKey('auto-delete-notice')), findsNothing);
      expect(find.text(AutoDeleteNoticeBanner.title), findsNothing);
      expect(tester.takeException(), isNull);
    });

    for (final variant in <(String, Size, double)>[
      ('320x740 @2x', const Size(320, 740), 2.0),
      ('720x560 @2x', const Size(720, 560), 2.0),
      ('900x560 @2x', const Size(900, 560), 2.0),
    ]) {
      testWidgets('the summary card scrolls inside the files header at '
          '${variant.$1}', (tester) async {
        final c = _NoticeBannerController();
        addTearDown(c.dispose);
        await _pumpHome(tester, c, variant.$2, scale: variant.$3);

        expect(tester.takeException(), isNull);
        final banner = find.byKey(const ValueKey('auto-delete-notice'));
        expect(banner, findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('files-header-scroll')),
            matching: banner,
          ),
          findsOneWidget,
        );

        // Scrolling the header must never take the TabBar with it or throw.
        await tester.drag(
          find.byKey(const ValueKey('files-header-scroll')),
          const Offset(0, -240),
        );
        await tester.pump();
        expect(find.byType(TabBar), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('900x560 keeps the storage overview below the summary', (
      tester,
    ) async {
      final c = _NoticeBannerController();
      addTearDown(c.dispose);
      await _pumpHome(tester, c, const Size(900, 560));

      final banner = find.byKey(const ValueKey('auto-delete-notice'));
      final storage = find.byKey(const ValueKey('storage-overview'));
      final headerScroll = find.byKey(const ValueKey('files-header-scroll'));
      expect(banner, findsOneWidget);
      expect(storage, findsOneWidget);

      // A two-line summary keeps the banner small enough that the 45 % header
      // still shows the storage card; the old full disclosure pushed it out.
      expect(tester.getSize(banner).height, lessThan(160));
      final viewport = tester.getRect(headerScroll);
      final storageRect = tester.getRect(storage);
      expect(storageRect.top, lessThan(viewport.bottom));
      expect(storage.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('at 900 wide the notice only lives in the list pane', (
      tester,
    ) async {
      final c = _NoticeBannerController();
      addTearDown(c.dispose);
      await _pumpHome(tester, c, const Size(900, 600));

      final banner = find.byKey(const ValueKey('auto-delete-notice'));
      expect(banner, findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('workbench-list-pane')),
          matching: banner,
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('workbench-detail-pane')),
          matching: banner,
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

RecorderController _controller() {
  return RecorderController(
    loadPersistedState: true,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
}

Future<void> _seed(AppSettings settings) =>
    AppSettingsStore.save(settings, strict: true);

Future<Map<String, dynamic>> _settingsJson() async =>
    jsonDecode(await _settingsFile.readAsString()) as Map<String, dynamic>;

/// Seeds always pin `autoRealtime: false`, so the load is observable from a
/// public field without adding a test-only getter to production code.
Future<void> _waitForLoad(RecorderController c) =>
    _until(() => !c.autoRealtime, reason: 'persisted settings were adopted');

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _untilAsync(
  Future<bool> Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Reads the controller library: the parent file plus every part in
/// `lib/state/recorder_controller/`, joined in deterministic order (parent
/// first, then parts sorted by path).
String _readControllerSource() {
  final parts = Directory('lib/state/recorder_controller')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    'lib/state/recorder_controller.dart',
    ...parts.map((file) => file.path),
  ].map((path) => File(path).readAsStringSync()).join('\n');
}

String _classBlock(String source, String className) {
  final start = source.indexOf('class $className');
  if (start < 0) fail('missing class $className');
  final open = source.indexOf('{', start);
  if (open < 0) fail('missing body of $className');
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (source[i] == '{') depth++;
    if (source[i] == '}') {
      depth--;
      if (depth == 0) return source.substring(open, i + 1);
    }
  }
  fail('unterminated class $className');
}

String _methodBody(String source, String signature) {
  final start = source.indexOf(signature);
  if (start < 0) fail('missing method $signature');
  final open = source.indexOf('{', start + signature.length);
  if (open < 0) fail('missing body of $signature');
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (source[i] == '{') depth++;
    if (source[i] == '}') {
      depth--;
      if (depth == 0) return source.substring(open, i + 1);
    }
  }
  fail('unterminated method $signature');
}

Future<void> _pumpHome(
  WidgetTester tester,
  RecorderController controller,
  Size size, {
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const HomeScreen(),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

/// A controller with an explicit notice state; no disk I/O is involved.
class _NoticeBannerController extends RecorderController {
  _NoticeBannerController({this.noticeVisible = true})
    : super(loadPersistedState: false);

  bool noticeVisible;
  int ackCalls = 0;

  @override
  bool get shouldShowAutoDeleteNotice => noticeVisible;

  @override
  void acknowledgeAutoDeleteNotice() {
    ackCalls++;
    noticeVisible = false;
    notifyListeners();
  }
}
