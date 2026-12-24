// The cold-start timeline must be wired into the real startup path.
//
// This file has three layers:
//   1. Source-level wiring assertions on `lib/main.dart` (the same pattern as
//      `menu_bar_handler_test.dart`): the timeline is constructed first, the
//      menu-bar sink goes through the public `pushMenuBarSnapshot`, the
//      transcripts sink is set before `RecorderController`, and the first-frame
//      callback is registered after `runApp`.
//   2. Behaviour of `pushMenuBarSnapshot` against a mocked `soundcore/menubar`
//      channel: the first snapshot is marked only after a successful call; a
//      throwing channel leaves it absent and the presenter survives.
//   3. The real `RecorderController` startup transcript load: measured exactly
//      once, still unawaited, and a held `debugLoadGate` cannot block the
//      first-frame mark.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/menu_bar_localization.dart';
import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/platform/menu_bar_presenter.dart';
import 'package:anker_recorder/platform/startup_timeline.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

const _segments = <String>[
  'native.statusItem',
  'dart.main',
  'dart.firstSnapshot',
  'dart.firstFrame',
  'bridge.ready',
  'bridge.tcp',
  'bridge.readbackArmed',
  'dart.transcriptsLoad',
];

class _FakeClock {
  Duration now = Duration.zero;

  Duration call() => now;
}

Map<String, String> _marks(String line) {
  final values = <String, String>{};
  for (final name in _segments) {
    final match = RegExp('\\b${RegExp.escape(name)}=(\\S+)').firstMatch(line);
    if (match != null) values[name] = match.group(1)!;
  }
  return values;
}

String _source(String path) => File(path).readAsStringSync();

/// Reads the controller library: the parent file plus every part in
/// `lib/state/recorder_controller/`, joined in deterministic order (parent
/// first, then parts sorted by path).
String _controllerSource() {
  final parts = Directory('lib/state/recorder_controller')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    'lib/state/recorder_controller.dart',
    ...parts.map((file) => file.path),
  ].map(_source).join('\n');
}

StartupTimeline _recordingTimeline(_FakeClock clock, List<String> lines) {
  final timeline = StartupTimeline(
    clock: clock.call,
    schedule: (_, _) {},
    sink: lines.add,
  );
  addTearDown(timeline.dispose);
  return timeline;
}

const _emptySnapshot = MenuBarSnapshot(
  connected: false,
  bound: false,
  scanning: false,
  busy: false,
  recording: false,
  paused: false,
  deviceName: null,
  micBattery: null,
  boxBattery: null,
  micCharging: false,
  boxCharging: false,
  audioProfile: 'shirt',
  stateLabel: '未连接',
  status: null,
  error: null,
  devices: <MenuBarDevice>[],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;

  setUpAll(() async {
    root = await installAppTestRoot('startup_wiring_');
  });

  tearDownAll(() async {
    TranscriptStore.loadTimingSink = null;
    TranscriptStore.debugLoadGate = null;
    await removeAppTestRoot(root);
  });

  setUp(() async {
    TranscriptStore.loadTimingSink = null;
    TranscriptStore.debugLoadGate = null;
    final transcripts = root.transcriptsFile;
    for (final path in [
      transcripts.path,
      '${transcripts.path}.tmp',
      root.settingsFile.path,
    ]) {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.file) {
        await File(path).delete();
      }
    }
    final profileFile = BridgeService.debugProfileFileOverride;
    if (profileFile != null && profileFile.existsSync()) {
      await profileFile.delete();
    }
  });

  group('main.dart wiring', () {
    test(
      'the timeline is built first, then attached before bridge.start()',
      () {
        final main = _source('lib/main.dart');
        final ensure = main.indexOf(
          'WidgetsFlutterBinding.ensureInitialized();',
        );
        final constructor = main.indexOf('final startup = StartupTimeline(');
        final bleSetup = main.indexOf(
          'final controller = RecorderController();',
        );
        expect(ensure, greaterThanOrEqualTo(0));
        expect(constructor, greaterThan(ensure));
        expect(bleSetup, greaterThan(constructor));
        expect(
          main.substring(ensure, constructor),
          isNot(contains('await ')),
          reason:
              'dart.main must be the first executable step after the binding',
        );
        expect(main, contains("..mark('dart.main', src: 'dart')"));

        final attach = main.indexOf(
          'BridgeService.instance.attachStartupTimeline(startup)',
        );
        final start = main.indexOf('bridge.start(');
        expect(attach, greaterThanOrEqualTo(0));
        expect(start, greaterThan(attach));
      },
    );

    test('the native status-item query is wired and fire-and-forget', () {
      final main = _source('lib/main.dart');
      final query = main.indexOf('queryNativeStartup(startup)');
      expect(
        query,
        greaterThanOrEqualTo(0),
        reason:
            'deleting this call would leave native.statusItem absent forever',
      );
      expect(
        main.substring(query - 20, query),
        contains('unawaited('),
        reason: 'main() must not block startup on the channel reply',
      );
      expect(
        query,
        greaterThan(main.indexOf("..mark('dart.main'")),
        reason: 'the query starts after the Dart-side mark',
      );
    });

    test('the presenter sink is the public pushMenuBarSnapshot helper', () {
      final main = _source('lib/main.dart');
      expect(
        main,
        contains('sink: (json) => pushMenuBarSnapshot(json, startup),'),
      );
      final presenter = RegExp(
        r'MenuBarPresenter\([\s\S]*?\)\s*\.\.start\(\)\s*;',
      ).firstMatch(main);
      expect(presenter, isNotNull);
      expect(presenter!.group(0), contains('pushMenuBarSnapshot'));

      final function = main.indexOf('Future<void> pushMenuBarSnapshot(');
      expect(function, greaterThanOrEqualTo(0));
      final prefixStart = function > 300 ? function - 300 : 0;
      expect(
        main.substring(prefixStart, function),
        isNot(contains('@visibleForTesting')),
        reason: 'the startup snapshot sink is production code, not a test seam',
      );
      final body = main.substring(
        function,
        main.indexOf('/// Routes a `soundcore/menubar` call.', function),
      );
      expect(body, contains("invokeMethod<void>('updateSnapshot', json)"));
      expect(
        body,
        contains("timeline.mark('dart.firstSnapshot', src: 'dart')"),
      );
      expect(
        body.indexOf('invokeMethod<void>'),
        lessThan(body.indexOf("timeline.mark('dart.firstSnapshot'")),
        reason: 'the mark must follow the successful channel call',
      );
    });

    test(
      'the transcripts sink is set before the controller and not awaited',
      () {
        final main = _source('lib/main.dart');
        final sinkLine = main
            .split('\n')
            .firstWhere(
              (line) => line.contains('TranscriptStore.loadTimingSink'),
              orElse: () => '',
            );
        expect(sinkLine, contains('startup.markTranscripts'));
        expect(
          main.indexOf('TranscriptStore.loadTimingSink'),
          lessThan(main.indexOf('final controller = RecorderController(')),
        );

        final controller = _controllerSource();
        expect(
          RegExp(r'_transcriptsLoaded\s*=\s*_loadPersistedTranscripts\(\);')
              .hasMatch(controller),
          isTrue,
          reason: 'the startup load must stay unawaited',
        );
        expect(
          controller,
          isNot(contains('await _loadPersistedTranscripts()')),
          reason: 'awaiting the load would make it a startup dependency',
        );

        final store = _source('lib/state/transcript_store.dart');
        expect(store, contains("import '../platform/startup_timeline.dart';"));
        expect(
          store,
          contains('compute('),
          reason: 'the transcript parse/serialisation runs on a worker isolate',
        );

        final timing = _source('lib/platform/startup_timeline.dart');
        expect(timing, contains('class TranscriptLoadTiming'));
        expect(timing, contains('typedef TranscriptLoadTimingSink'));
        expect(
          timing,
          isNot(contains("import '../state/")),
          reason: 'the timeline must not depend on controller state',
        );
      },
    );

    test('the initial localization push precedes the presenter on macOS', () {
      final main = _source('lib/main.dart');
      final macos = main.indexOf(
        'if (defaultTargetPlatform == TargetPlatform.macOS) {',
      );
      final push = main.indexOf('await pushMenuBarLocalization();', macos);
      final presenter = main.indexOf(
        '_menuBarPresenter = MenuBarPresenter(',
        macos,
      );
      expect(macos, greaterThanOrEqualTo(0));
      expect(push, greaterThan(macos));
      expect(
        presenter,
        greaterThan(push),
        reason: 'the native table must be ready before the first snapshot',
      );
      expect(
        main.contains(
          RegExp(
            r'await pushMenuBarLocalization\(\);\s*'
            r'_menuBarPresenter = MenuBarPresenter\(',
          ),
        ),
        isTrue,
      );
      // The push takes no StartupTimeline argument and adds no mark/segment.
      expect(main, isNot(contains('pushMenuBarLocalization(startup')));
      final localization = _source('lib/l10n/menu_bar_localization.dart');
      expect(localization, isNot(contains('StartupTimeline')));
      expect(localization, isNot(contains('startup_timeline')));
      expect(
        _source('lib/platform/startup_timeline.dart'),
        isNot(contains('menuBarLocalization')),
        reason: 'the menu-bar table push is not a cold-start segment',
      );
    });

    test('the initial localization push waits for bootstrapAppL10n', () {
      final main = _source('lib/main.dart');
      final declaration = RegExp(r'final (\w+) = bootstrapAppL10n\(')
          .firstMatch(main);
      expect(
        declaration,
        isNotNull,
        reason: 'startup must keep the bootstrap future so macOS can await it',
      );
      final future = declaration!.group(1)!;
      expect(
        main,
        isNot(contains('unawaited(bootstrapAppL10n(')),
        reason: 'the bootstrap must be awaited before the first table push',
      );
      expect(
        main.indexOf('final controller = RecorderController();'),
        greaterThan(declaration.start),
      );
      final macos = main.indexOf(
        'if (defaultTargetPlatform == TargetPlatform.macOS) {',
      );
      final awaitBootstrap = main.indexOf('await $future;', macos);
      final push = main.indexOf('await pushMenuBarLocalization();', macos);
      expect(macos, greaterThanOrEqualTo(0));
      expect(awaitBootstrap, greaterThan(macos));
      expect(
        push,
        greaterThan(awaitBootstrap),
        reason:
            'the first menu-bar table must carry the locale the bootstrap '
            'resolved',
      );
    });

    test(
      'locale switches re-push localization from the macOS binding callback',
      () {
        final main = _source('lib/main.dart');
        final binding = main.indexOf('AppLocaleBinding(');
        expect(binding, greaterThanOrEqualTo(0));
        final callback = main.indexOf('onLocaleApplied: (_) {', binding);
        expect(callback, greaterThan(binding));
        final blockStart = main.indexOf('{', callback);
        final blockEnd = blockStart +
            RegExp(r'\n\s*},').firstMatch(main.substring(blockStart))!.start;
        expect(blockEnd, greaterThan(blockStart));
        final block = main.substring(blockStart, blockEnd);
        expect(
          block,
          contains('if (defaultTargetPlatform == TargetPlatform.macOS) {'),
        );
        expect(block, contains('unawaited(pushMenuBarLocalization());'));
      },
    );

    test(
      'the initial push sends updateLocalization with the active locale',
      () async {
        const channel = MethodChannel('soundcore/menubar');
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        resetMenuBarLocalizationPushState();
        addTearDown(resetMenuBarLocalizationPushState);
        AppL10n.apply(const Locale('zh'));
        addTearDown(() => AppL10n.apply(const Locale('zh')));

        await pushMenuBarLocalization();

        expect(calls, hasLength(1));
        expect(calls.single.method, 'updateLocalization');
        final payload = calls.single.arguments as Map<Object?, Object?>;
        expect(payload['locale'], 'zh');
        final strings = payload['strings'] as Map<Object?, Object?>;
        expect(strings, hasLength(58));
        expect(strings.containsKey('locale'), isFalse);
        expect(strings['stateConnecting'], '正在连接…');
      },
    );

    test('runApp precedes the one-shot first-frame registration', () {
      final main = _source('lib/main.dart');
      final runApp = main.indexOf('runApp(SoundcoreManagerApp(');
      final firstFrame = main.indexOf('markFirstFrameOnNextFrame(startup)');
      expect(runApp, greaterThanOrEqualTo(0));
      expect(firstFrame, greaterThan(runApp));
      expect(
        _source('lib/platform/startup_timeline.dart'),
        contains('addPostFrameCallback'),
      );
    });

    test(
      'startup lines use the release-visible shared log, not a test seam',
      () {
        final main = _source('lib/main.dart');
        final constructor = main.substring(
          main.indexOf('final startup = StartupTimeline('),
          main.indexOf(
            '..mark(',
            main.indexOf('final startup = StartupTimeline('),
          ),
        );
        expect(
          constructor,
          contains('BridgeService.instance.logStartup'),
          reason: 'debugPrint is a no-op in release',
        );
        for (final path in const [
          'lib/main.dart',
          'lib/platform/startup_timeline.dart',
          'lib/state/transcript_store.dart',
        ]) {
          expect(
            _source(path),
            isNot(contains('appendAppLog')),
            reason: '$path must not call the @visibleForTesting appender',
          );
        }
        final timeline = _source('lib/platform/startup_timeline.dart');
        expect(timeline, isNot(contains('print(')));
        expect(
          _source('lib/audio/pcm_tap.dart'),
          isNot(contains('startup_timeline')),
          reason: 'the audio path must not observe cold start',
        );
      },
    );
  });

  group('pushMenuBarSnapshot channel', () {
    const channel = MethodChannel('soundcore/menubar');

    void mockMenubar(Future<Object?> Function(MethodCall call) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, handler);
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
    }

    test(
      'dart.firstSnapshot is marked only after updateSnapshot returns',
      () async {
        final clock = _FakeClock()..now = const Duration(milliseconds: 42);
        final lines = <String>[];
        final timeline = _recordingTimeline(clock, lines);
        final calls = <MethodCall>[];
        mockMenubar((call) async {
          calls.add(call);
          return null;
        });

        final json = <String, Object?>{'connected': false, 'stateLabel': '未连接'};
        await pushMenuBarSnapshot(json, timeline);

        expect(calls, hasLength(1));
        expect(calls.single.method, 'updateSnapshot');
        expect(calls.single.arguments, containsPair('connected', false));

        timeline.emitSummary();
        expect(
          _marks(lines.single)['dart.firstSnapshot'],
          matches(RegExp(r'^\+\d+ms$')),
        );
      },
    );

    test(
      'a failed updateSnapshot leaves the mark absent and the presenter alive',
      () async {
        final clock = _FakeClock();
        final lines = <String>[];
        final timeline = _recordingTimeline(clock, lines);
        mockMenubar((call) async => throw PlatformException(code: 'boom'));

        final source = ChangeNotifier();
        addTearDown(source.dispose);
        final presenter = MenuBarPresenter(
          source: source,
          snapshot: () => _emptySnapshot,
          sink: (json) => pushMenuBarSnapshot(json, timeline),
        );
        addTearDown(presenter.dispose);
        presenter.start();
        await pumpEventQueue(times: 10);

        timeline.emitSummary();
        expect(_marks(lines.single)['dart.firstSnapshot'], 'absent');
      },
    );
  });

  group('transcript measurement', () {
    test('the real controller startup load is measured exactly once', () async {
      final profileFile = BridgeService.debugProfileFileOverride;
      expect(
        profileFile,
        isNotNull,
        reason: 'flutter_test_config.dart must install the profile-file seam',
      );
      expect(
        BridgeService.instance.profile,
        AudioProfile.shirt,
        reason: 'the shared service must start at its default profile',
      );

      await root.transcriptsFile.parent.create(recursive: true);
      await root.transcriptsFile.writeAsString(
        jsonEncode(<String, Object?>{
          'version': 2,
          'byPath': <String, String>{'/tmp/a.wav': '说话人 1：你好'},
        }),
      );
      // Persisted settings ask for `far`. Applying it must go to the injected
      // sink; the real BridgeService would write `profileFile` instead.
      await root.settingsFile.writeAsString(
        jsonEncode(<String, Object?>{'audioProfile': AudioProfile.far.id}),
      );

      final clock = _FakeClock();
      final lines = <String>[];
      final timeline = _recordingTimeline(clock, lines);
      final timings = <TranscriptLoadTiming>[];
      final reported = Completer<TranscriptLoadTiming>();
      TranscriptStore.loadTimingSink = (timing) {
        timings.add(timing);
        timeline.markTranscripts(timing);
        if (!reported.isCompleted) reported.complete(timing);
      };
      addTearDown(() => TranscriptStore.loadTimingSink = null);

      final profileWrites = <AudioProfile>[];
      final applied = Completer<AudioProfile>();
      final controller = RecorderController(
        loadPersistedState: true,
        audioProfileSink: (profile) async {
          profileWrites.add(profile);
          if (!applied.isCompleted) applied.complete(profile);
        },
      );
      addTearDown(controller.dispose);

      final timing = await reported.future.timeout(const Duration(seconds: 5));
      await applied.future.timeout(const Duration(seconds: 5));
      expect(profileWrites, [AudioProfile.far]);
      expect(controller.audioProfile, AudioProfile.far);
      expect(
        BridgeService.instance.profile,
        AudioProfile.shirt,
        reason: 'the injected sink must replace the real setProfile call',
      );
      await BridgeService.instance.debugProfileWritesIdle;
      expect(
        profileFile!.existsSync(),
        isFalse,
        reason: 'no profile write may reach the configured file',
      );
      expect(timings, hasLength(1));
      expect(timing.ok, isTrue);
      expect(timing.bytes, root.transcriptsFile.lengthSync());
      expect(timing.total, greaterThanOrEqualTo(timing.read));
      expect(timing.total, greaterThanOrEqualTo(timing.decode));
      expect(timing.read, greaterThanOrEqualTo(Duration.zero));
      expect(timing.decode, greaterThanOrEqualTo(Duration.zero));

      timeline.emitSummary();
      expect(lines, hasLength(1));
      expect(lines.single, contains('dart.transcriptsLoad='));
      expect(lines.single, contains('total='));
      expect(lines.single, contains('read='));
      expect(lines.single, contains('decode='));
      expect(
        lines.single,
        contains('bytes=${root.transcriptsFile.lengthSync()}'),
      );
      expect(lines.single, contains('ok=true'));
    });

    testWidgets('a held transcript load cannot postpone the first frame', (
      tester,
    ) async {
      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });

      final clock = _FakeClock();
      final lines = <String>[];
      final timeline = _recordingTimeline(clock, lines);
      final timings = <TranscriptLoadTiming>[];
      TranscriptStore.loadTimingSink = (timing) {
        timings.add(timing);
        timeline.markTranscripts(timing);
      };
      addTearDown(() => TranscriptStore.loadTimingSink = null);

      late Future<Object?> load;
      await tester.runAsync(() async {
        load = TranscriptStore.loadResult();
        await Future<void>.delayed(Duration.zero);
      });
      expect(timings, isEmpty, reason: 'the load is still parked on the gate');

      await tester.pumpWidget(const SizedBox());
      markFirstFrameOnNextFrame(timeline);
      await tester.pump();
      timeline.emitSummary();

      expect(lines, hasLength(1));
      expect(
        _marks(lines.single)['dart.firstFrame'],
        matches(RegExp(r'^[+-]\d+ms$')),
      );
      expect(_marks(lines.single)['dart.transcriptsLoad'], 'absent');

      await tester.runAsync(() async {
        gate.complete();
        await load.timeout(const Duration(seconds: 5));
      });
      expect(timings, hasLength(1));
      expect(lines, hasLength(2));
      expect(lines[1], contains('late=1'));
      expect(lines[1], contains('dart.transcriptsLoad'));
    });
  });
}
