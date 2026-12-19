// Cold-start observability: the pure timeline contract.
//
// Every test injects a monotonic fake clock and a recording scheduler, so no
// real 5 s timer is left behind and no assertion depends on wall-clock time.
// The tests pin *shape* (one `[Startup]` summary, `src=` sides, first-value
// latch, absent, one late line per late stage, no write before the summary)
// rather than any millisecond value. The values pinned literally are the ones
// the contract names: the native negative offset, `markAgo`'s negative result,
// and the explicit `markAt`/`observedAt` instants a test hands in.

import 'dart:io';

import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/platform/startup_timeline.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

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

  void advance(Duration delta) => now += delta;

  Duration call() => now;
}

/// Parses the `name=value` token of every timeline segment.
///
/// Exactly one token per segment is part of the contract; a duplicate would
/// be invisible to a map that keeps the first match.
Map<String, String> _marks(String line) {
  final values = <String, String>{};
  for (final name in _segments) {
    final matches = RegExp('\\b${RegExp.escape(name)}=(\\S+)').allMatches(line);
    expect(
      matches.length,
      lessThanOrEqualTo(1),
      reason: '$name appears more than once in: $line',
    );
    if (matches.isNotEmpty) values[name] = matches.first.group(1)!;
  }
  return values;
}

List<String> _srcSides(String line) => RegExp(r'src=(native|dart|helper)')
    .allMatches(line)
    .map((match) => match.group(1)!)
    .toList();

/// One timeline wired to a recorder sink and a recorder schedule.
class _Harness {
  _Harness() {
    timeline = StartupTimeline(
      clock: clock.call,
      schedule: (delay, callback) => scheduled.add((delay, callback)),
      sink: lines.add,
    );
  }

  final clock = _FakeClock();
  final lines = <String>[];
  final scheduled = <(Duration, void Function())>[];
  late final StartupTimeline timeline;

  void fireSummary() => scheduled.single.$2();

  String get summary => lines.single;
}

void main() {
  group('schedule', () {
    test('the constructor registers exactly one 5 s summary callback', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);

      expect(harness.scheduled, hasLength(1));
      expect(harness.scheduled.single.$1, const Duration(seconds: 5));
      // Nothing is written by scheduling: a stage mark is memory-only.
      harness.timeline.mark('dart.main');
      expect(harness.lines, isEmpty);

      harness.clock.advance(const Duration(milliseconds: 5002));
      harness.fireSummary();
      expect(harness.lines, hasLength(1));
      expect(harness.summary, startsWith('[Startup] origin=cold-start'));
    });

    test('a no-op schedule writes nothing until emitSummary', () async {
      final lines = <String>[];
      final timeline = StartupTimeline(
        clock: _FakeClock().call,
        schedule: (_, _) {},
        sink: lines.add,
      );
      addTearDown(timeline.dispose);
      await Future<void>.delayed(Duration.zero);
      expect(lines, isEmpty, reason: 'a no-op schedule must not emit on its own');
      timeline.emitSummary();
      expect(lines, hasLength(1));
    });

    test('the production default uses a Timer and main.dart keeps it', () {
      final source = File(
        'lib/platform/startup_timeline.dart',
      ).readAsStringSync();
      expect(source, contains('_timer = Timer(summaryDelay, emitSummary);'));

      final mainSource = File('lib/main.dart').readAsStringSync();
      final start = mainSource.indexOf('final startup = StartupTimeline(');
      expect(start, greaterThanOrEqualTo(0));
      final constructor = mainSource.substring(
        start,
        mainSource.indexOf('..mark(', start),
      );
      expect(
        constructor,
        isNot(contains('schedule:')),
        reason: 'production must not replace the real 5 s timer with a no-op',
      );
      expect(constructor, isNot(contains('summaryDelay:')));
    });
  });

  group('summary line', () {
    test('one line covers all eight segments grouped by complete src set', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.timeline
        ..mark('dart.main', src: 'dart')
        ..noteHelperSpawn();
      harness.clock.advance(const Duration(milliseconds: 5002));
      harness.fireSummary();

      expect(harness.lines, hasLength(1));
      final line = harness.summary;
      expect(
        line,
        startsWith(
          '[Startup] origin=cold-start summaryAt=+5002ms helper.spawns=1',
        ),
      );
      expect(_srcSides(line), ['native', 'dart', 'helper']);
      expect(line, contains('src=native native.statusItem='));
      expect(line, contains('src=dart dart.main='));
      expect(line, contains('src=helper bridge.ready='));

      // Every segment is present exactly once; unmarked stages are `absent`,
      // never a fake `0ms`.
      final marks = _marks(line);
      expect(marks.keys.toSet(), _segments.toSet());
      expect(
        harness.lines.length,
        lessThanOrEqualTo(marks.length + 1),
        reason: 'one summary line only; a late line would exceed the bound',
      );
      expect(marks['dart.main'], matches(RegExp(r'^\+\d+ms$')));
      for (final name in _segments.where((name) => name != 'dart.main')) {
        expect(marks[name], 'absent', reason: '$name must be absent');
      }
      // key=value tokens only: a parser splitting on spaces never sees a bare
      // token without '=' apart from the fixed prefix words.
      for (final token in line.split(' ').skip(1)) {
        if (token.startsWith('src=')) continue;
        expect(token, contains('='), reason: 'unparseable token "$token"');
      }
    });

    test('mark is memory-only: 100 marks then one emitSummary', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      for (var i = 0; i < 100; i++) {
        harness.timeline.mark('dart.main');
        harness.timeline.observeHelperLine('[Bridge] queue=118ms');
      }
      expect(harness.lines, isEmpty, reason: 'marking must never write');
      harness.timeline.emitSummary();
      expect(harness.lines, hasLength(1));
      harness.timeline.emitSummary();
      expect(harness.lines, hasLength(1), reason: 'summary must be one-shot');
    });

    test('first value wins for every source', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);

      harness.clock.advance(const Duration(milliseconds: 100));
      expect(
        harness.timeline.observeHelperLine(
          'pcm2blackhole ready: soundcore Work id=93 out=48000Hz/1ch',
        ),
        'bridge.ready',
      );
      harness.clock.advance(const Duration(milliseconds: 50));
      expect(
        harness.timeline.observeHelperLine(
          '[Bridge] monitor listening on soundcore Work 48000Hz/1ch',
        ),
        'bridge.readbackArmed',
      );

      // A retry sequence must never overwrite the cold-start record: the
      // failure/profile lines are not stages at all.
      harness.clock.advance(const Duration(seconds: 1));
      expect(
        harness.timeline.observeHelperLine('[Bridge] helper exited (code 1)'),
        isNull,
      );
      expect(
        harness.timeline.observeHelperLine('[Bridge] profile=shirt'),
        isNull,
      );
      expect(
        harness.timeline.observeHelperLine(
          'pcm2blackhole ready: soundcore Work id=93 out=48000Hz/1ch',
        ),
        'bridge.ready',
        reason: 'the duplicate is recognised but latched',
      );
      expect(
        harness.timeline.observeHelperLine(
          '[Bridge] monitor listening on soundcore Work 48000Hz/1ch',
        ),
        'bridge.readbackArmed',
      );

      harness.clock.advance(const Duration(seconds: 4));
      harness.timeline.emitSummary();
      final marks = _marks(harness.summary);
      expect(marks['bridge.ready'], '+100ms');
      expect(marks['bridge.readbackArmed'], '+150ms');
    });

    test('a post-summary mark is written once as a late line', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.clock.advance(const Duration(milliseconds: 5000));
      harness.timeline.emitSummary();
      expect(harness.lines, hasLength(1));
      expect(_marks(harness.summary)['bridge.ready'], 'absent');

      harness.clock.advance(const Duration(seconds: 25));
      harness.timeline.observeHelperLine(
        '[Bridge] connected to 127.0.0.1:17890',
      );
      expect(harness.lines, hasLength(2));
      expect(harness.lines[1], startsWith('[Startup] origin=cold-start late=1 '));
      expect(harness.lines[1], contains('src=helper'));
      expect(harness.lines[1], contains('bridge.tcp'));
      expect(harness.lines[1], contains('30000'));

      // Every post-summary stage gets its own late line; a slow helper must
      // not lose bridge.readbackArmed behind bridge.tcp.
      harness.clock.advance(const Duration(seconds: 1));
      harness.timeline.mark('dart.firstFrame');
      harness.timeline.observeHelperLine(
        '[Bridge] monitor listening on soundcore Work 48000Hz/1ch',
      );
      expect(harness.lines, hasLength(4));
      expect(harness.lines[2], contains('src=dart'));
      expect(harness.lines[2], contains('dart.firstFrame'));
      expect(harness.lines[3], startsWith('[Startup] origin=cold-start late=1 '));
      expect(harness.lines[3], contains('src=helper'));
      expect(harness.lines[3], contains('bridge.readbackArmed'));
      expect(harness.lines[3], contains('31000'));

      // First value wins: a repeat of an already-late stage is latched, not
      // re-logged.
      harness.clock.advance(const Duration(seconds: 1));
      harness.timeline.mark('dart.firstFrame');
      harness.timeline.observeHelperLine(
        '[Bridge] monitor listening on soundcore Work 48000Hz/1ch',
      );
      expect(harness.lines, hasLength(4));
    });

    test('observeHelperLine records the pre-log observation instant', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      // Read at +100 ms, then simulate `_log` taking 100 ms of synchronous
      // disk latency before the timeline sees the line. The mark must stay at
      // the read instant, not jump to +200 ms.
      harness.clock.advance(const Duration(milliseconds: 100));
      final readAt = harness.clock.now;
      harness.clock.advance(const Duration(milliseconds: 100));
      harness.timeline.observeHelperLine(
        'pcm2blackhole ready: soundcore Work id=93 out=48000Hz/1ch',
        observedAt: readAt,
      );
      harness.clock.advance(const Duration(seconds: 4));
      harness.timeline.emitSummary();
      expect(_marks(harness.summary)['bridge.ready'], '+100ms');
    });

    test(
      'observeHelperLine keeps the stderr read instant when the log write lags',
      () {
        final harness = _Harness();
        addTearDown(harness.timeline.dispose);
        harness.clock.advance(const Duration(milliseconds: 300));
        final readAt = harness.clock.now; // when stderr was read
        harness.clock.advance(const Duration(milliseconds: 700)); // logging cost
        harness.timeline.observeHelperLine(
          'pcm2blackhole ready: soundcore Work id=93 out=48000Hz/1ch',
          observedAt: readAt,
        );
        harness.timeline.emitSummary();
        expect(_marks(harness.summary)['bridge.ready'], '+300ms');
      },
    );

    test('a missing helper never becomes 0ms', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.clock.advance(const Duration(seconds: 5));
      harness.timeline.emitSummary();
      for (final name in const [
        'bridge.ready',
        'bridge.tcp',
        'bridge.readbackArmed',
      ]) {
        expect(harness.summary, contains('$name=absent'));
        expect(harness.summary, isNot(contains('$name=0ms')));
        expect(harness.summary, isNot(contains('$name=+0ms')));
      }
    });

    test('a throwing sink never escapes the timeline', () {
      final scheduled = <(Duration, void Function())>[];
      final timeline = StartupTimeline(
        clock: _FakeClock().call,
        schedule: (delay, callback) => scheduled.add((delay, callback)),
        sink: (_) => throw StateError('sink exploded'),
      );
      addTearDown(timeline.dispose);

      expect(() {
        timeline.mark('dart.main');
        timeline.emitSummary();
        timeline.mark('dart.firstFrame');
      }, returnsNormally);
    });

    test('markAt records the given instant, markAgo subtracts from now', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.timeline.markAt('dart.main', const Duration(milliseconds: 100));
      harness.timeline.markAgo('dart.firstSnapshot', 50);
      harness.timeline.noteHelperSpawn();
      harness.timeline.noteHelperSpawn();
      expect(harness.lines, isEmpty);
      harness.timeline.emitSummary();
      final marks = _marks(harness.summary);
      // `at` is the value, not `now - at`: the clock is still at zero here, so
      // the old formula would have produced -100ms for a caller that measured
      // 100 ms after startup.
      expect(marks['dart.main'], '+100ms');
      // markAgo keeps its `now - ago` semantics: an instant that predates the
      // timeline is truthful, not clamped to zero.
      expect(marks['dart.firstSnapshot'], matches(RegExp(r'^-\d+ms$')));
      expect(harness.summary, contains('helper.spawns=2'));
    });

    test('markAt never re-bases an instant onto the current clock', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.clock.advance(const Duration(milliseconds: 500));
      // Measured 120 ms after startup, handed over 380 ms later.
      harness.timeline.markAt(
        'dart.firstFrame',
        const Duration(milliseconds: 120),
      );
      harness.clock.advance(const Duration(milliseconds: 500));
      harness.timeline.emitSummary();
      expect(
        _marks(harness.summary)['dart.firstFrame'],
        '+120ms',
        reason: 'the recorded value is `at`, not `now - at` (which is 380ms)',
      );
    });

    test('dispose cancels the summary and silences later marks', () {
      final harness = _Harness();
      harness.timeline.dispose();
      harness.clock.advance(const Duration(seconds: 5));
      harness.fireSummary();
      harness.timeline.mark('dart.main');
      // The native channel reply and a late helper line both must stay
      // silent after dispose, not just the plain mark path.
      harness.timeline.markNativeStatusItemAt(41);
      harness.timeline.observeHelperLine(
        '[Bridge] connected to 127.0.0.1:17890',
      );
      harness.timeline.emitSummary();
      expect(harness.lines, isEmpty);
    });

    test('diagnostic monitor lines never mark a startup stage', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      for (final line in const [
        '[Bridge] monitor sleeping',
        '[Bridge] monitor wake failed; sleep disabled for this helper',
        '[Bridge] monitor wake timed out; sleep disabled for this helper',
        '[Bridge] monitor pre-roll timeout; releasing buffered audio',
        '[Bridge] monitor pre-roll cap reached; releasing buffered audio',
        '[Bridge] monitor pre-roll dropped 120ms',
        '[Bridge] monitor idle self-check: readback ok',
        '[Bridge] monitor idle self-check: no tap callback',
      ]) {
        expect(harness.timeline.observeHelperLine(line), isNull, reason: line);
      }
      harness.timeline.emitSummary();
      expect(harness.lines, hasLength(1));
      for (final name in const [
        'bridge.ready',
        'bridge.tcp',
        'bridge.readbackArmed',
      ]) {
        expect(_marks(harness.summary)[name], 'absent', reason: name);
      }
    });

    test('a wake-up monitor line keeps the first readback mark', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.clock.advance(const Duration(milliseconds: 100));
      expect(
        harness.timeline.observeHelperLine(
          'pcm2blackhole ready: soundcore Work id=93 out=48000Hz/1ch',
        ),
        'bridge.ready',
      );
      harness.clock.advance(const Duration(milliseconds: 50));
      expect(
        harness.timeline.observeHelperLine(
          '[Bridge] monitor listening on soundcore Work 48000Hz/1ch',
        ),
        'bridge.readbackArmed',
      );
      harness.clock.advance(const Duration(seconds: 20));
      expect(
        harness.timeline.observeHelperLine('[Bridge] monitor sleeping'),
        isNull,
      );
      harness.clock.advance(const Duration(seconds: 25));
      expect(
        harness.timeline.observeHelperLine(
          '[Bridge] monitor listening on soundcore Work 48000Hz/1ch',
        ),
        'bridge.readbackArmed',
      );
      harness.clock.advance(const Duration(seconds: 4));
      harness.timeline.emitSummary();
      final marks = _marks(harness.summary);
      expect(marks['bridge.ready'], '+100ms');
      expect(marks['bridge.readbackArmed'], '+150ms');
    });
  });

  group('transcript timing', () {
    test('the mark carries total/read/decode/bytes/ok', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.clock.advance(const Duration(milliseconds: 120));
      harness.timeline.markTranscripts(
        const TranscriptLoadTiming(
          total: Duration(milliseconds: 120),
          read: Duration(milliseconds: 4),
          decode: Duration(milliseconds: 116),
          bytes: 2048,
          ok: true,
        ),
      );
      harness.timeline.emitSummary();
      expect(
        harness.summary,
        matches(
          RegExp(
            r'dart\.transcriptsLoad=\+\d+ms total=\+\d+ms read=\+\d+ms '
            r'decode=\+\d+ms bytes=2048 ok=true',
          ),
        ),
      );
    });

    test('a failed load keeps ok=false in the detail', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.timeline.markTranscripts(
        const TranscriptLoadTiming(
          total: Duration(milliseconds: 2),
          read: Duration(milliseconds: 0),
          decode: Duration(milliseconds: 1),
          bytes: 0,
          ok: false,
        ),
      );
      harness.timeline.emitSummary();
      expect(harness.summary, contains('ok=false'));
      expect(harness.summary, contains('bytes=0'));
    });
  });

  group('native status item', () {
    test('41 and 41.0 both render as the literal negative offset', () {
      for (final agoMs in <num>[41, 41.0]) {
        final harness = _Harness();
        addTearDown(harness.timeline.dispose);
        harness.timeline.markNativeStatusItemAt(agoMs);
        expect(harness.timeline.elapsed, Duration.zero);
        harness.timeline.emitSummary();
        expect(harness.summary, contains('native.statusItem=-41ms'));
        expect(harness.summary, isNot(contains('native.statusItem=+0ms')));
        expect(harness.summary, isNot(contains('native.statusItem=0ms')));
        expect(harness.summary, contains('src=native'));
      }
    });

    test('the reply is subtracted from the query-send instant', () {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      harness.clock.advance(const Duration(milliseconds: 100));
      // The query was sent at t=0; the status item was installed 41 ms before
      // that. Channel round-trip time must not be folded into the segment.
      harness.timeline.markNativeStatusItemAt(
        41,
        requestedAt: Duration.zero,
      );
      harness.timeline.emitSummary();
      expect(harness.summary, contains('native.statusItem=-41ms'));
    });

    test('a real query reply marks the negative offset', () async {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      const channel = MethodChannel('test/startup/success');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (call) async {
              expect(call.method, 'statusItem');
              return <String, Object?>{'statusItemAgoMs': 41};
            },
          );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding
            .instance
            .defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      await queryNativeStartup(harness.timeline, channel: channel);
      harness.timeline.emitSummary();
      expect(harness.summary, contains('native.statusItem=-41ms'));
      expect(harness.summary, contains('src=native'));
    });

    test('null, string and installed:false replies stay absent', () async {
      const payloads = <Object?>[
        <String, Object?>{'statusItemAgoMs': null},
        <String, Object?>{'statusItemAgoMs': '41'},
        <String, Object?>{'installed': false},
        'not-a-map',
      ];
      for (var i = 0; i < payloads.length; i++) {
        final harness = _Harness();
        addTearDown(harness.timeline.dispose);
        final channel = MethodChannel('test/startup/absent_$i');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async => payloads[i]);
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );

        await queryNativeStartup(harness.timeline, channel: channel);
        harness.timeline.emitSummary();
        expect(
          _marks(harness.summary)['native.statusItem'],
          'absent',
          reason: 'payload $i must not produce a mark',
        );
      }
    });

    test('a missing handler never throws and leaves the segment absent', () async {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      // flutter_test has no handler on soundcore/startup by default.
      await expectLater(queryNativeStartup(harness.timeline), completes);
      harness.timeline.emitSummary();
      expect(_marks(harness.summary)['native.statusItem'], 'absent');
    });
  });

  group('first frame', () {
    testWidgets('the post-frame callback marks dart.firstFrame', (tester) async {
      final harness = _Harness();
      addTearDown(harness.timeline.dispose);
      await tester.pumpWidget(const SizedBox());
      markFirstFrameOnNextFrame(harness.timeline);
      await tester.pump();
      harness.timeline.emitSummary();
      expect(harness.lines, hasLength(1));
      expect(
        _marks(harness.summary)['dart.firstFrame'],
        matches(RegExp(r'^[+-]\d+ms$')),
      );
    });
  });

  group('release-visible sink', () {
    test(
      'BridgeService.logStartup appends an ISO-prefixed [Startup] line',
      () async {
        final temp = Directory.systemTemp.createTempSync('startup_log_sink_');
        addTearDown(() {
          if (temp.existsSync()) temp.deleteSync(recursive: true);
        });
        final logFile = File('${temp.path}/soundcore-bridge.log');
        final service = BridgeService.forTesting(logFile: logFile);
        final timeline = StartupTimeline(
          clock: _FakeClock().call,
          schedule: (_, _) {},
          sink: service.logStartup,
        );
        addTearDown(timeline.dispose);

        timeline
          ..mark('dart.main', src: 'dart')
          ..emitSummary();
        // The line is queued, not written on the caller's thread; flush before
        // reading so the assertion does not race the writer.
        await service.flushLog();

        final lines = logFile.readAsLinesSync();
        expect(lines, hasLength(1));
        expect(
          lines.single,
          matches(RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+ ')),
        );
        expect(lines.single, contains('[Startup] origin=cold-start'));
        expect(lines.single, contains('dart.main='));
      },
    );

    test(
      'the shared log rotates to .log.1 at 1 MB and keeps the old session',
      () async {
        final temp = Directory.systemTemp.createTempSync('startup_log_rotate_');
        addTearDown(() {
          if (temp.existsSync()) temp.deleteSync(recursive: true);
        });
        final oldContent = 'x' * (1024 * 1024 + 1);
        final logFile = File('${temp.path}/soundcore-bridge.log')
          ..writeAsStringSync(oldContent);
        final service = BridgeService.forTesting(logFile: logFile);

        service.logStartup('[Startup] origin=cold-start summaryAt=+5000ms');
        await service.flushLog();

        expect(logFile.lengthSync(), lessThan(1024 * 1024));
        final content = logFile.readAsStringSync();
        expect(content, isNot(contains('xxxxxxxx')));
        expect(content, contains('[Startup] origin=cold-start'));
        // The session that hit the threshold survives byte for byte instead of
        // being truncated away.
        final rotated = File('${logFile.path}.1');
        expect(rotated.existsSync(), isTrue);
        expect(rotated.readAsStringSync(), oldContent);
      },
    );
  });
}
