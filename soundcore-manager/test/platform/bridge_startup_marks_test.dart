// Helper stderr → cold-start timeline mapping.
//
// Two layers are pinned here:
//   1. The literal helper lines (copied verbatim from bridge/main.swift) map to
//      exactly the three bridge.* segments; App-written lines, profile/queue
//      chatter and every failure line map to nothing. This is the negative
//      control against the tempting wrong implementation "BridgeHealth.isReady
//      → bridge.ready": `[Bridge] audio profile=` is mapped to ready by the
//      health parser, yet it must never produce a startup mark.
//   2. The real BridgeService stderr listener is the only path that feeds the
//      timeline. The same /bin/sh output marks the three segments when a
//      timeline is attached and leaves all three absent when it is not.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/platform/startup_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

const _readyLine = 'pcm2blackhole ready: soundcore Work id=93 out=48000Hz/1ch';
const _tcpLine = '[Bridge] connected to 127.0.0.1:17890';
const _monitorLine =
    '[Bridge] monitor listening on soundcore Work 48000Hz/1ch';

const _ignoredLines = <String>[
  '[Bridge] audio profile=shirt',
  '[Bridge] audio profile=shirt (live)',
  '[Bridge] profile=shirt',
  '[Bridge] helper args parent-pid=123',
  '[Bridge] queue=118ms',
  '[Bridge] monitor start failed: err',
  '[Bridge] could not connect to 127.0.0.1:17890',
  '[Bridge] engine restart succeeded',
  '[Bridge] monitor sleeping',
  '[Bridge] monitor wake failed; sleep disabled for this helper',
  '[Bridge] monitor wake timed out; sleep disabled for this helper',
  '[Bridge] monitor pre-roll timeout; releasing buffered audio',
  '[Bridge] monitor pre-roll cap reached; releasing buffered audio',
  '[Bridge] monitor pre-roll dropped 120ms',
  '[Bridge] monitor idle self-check: readback ok',
  '[Bridge] monitor idle self-check: no tap callback',
];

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

StartupTimeline _recordingTimeline(List<String> lines) {
  final timeline = StartupTimeline(
    clock: _FakeClock().call,
    schedule: (_, _) {},
    sink: lines.add,
  );
  addTearDown(timeline.dispose);
  return timeline;
}

/// Prints the three helper evidence lines to stderr, then stays alive so the
/// service owns a live child until `stop()`.
const _stderrScript =
    "printf 'pcm2blackhole ready: soundcore Work id=93 out=48000Hz/1ch\\n"
    "[Bridge] connected to 127.0.0.1:17890\\n"
    "[Bridge] monitor listening on soundcore Work 48000Hz/1ch\\n' >&2; exec cat";

void main() {
  group('literal helper lines', () {
    test('the three evidence lines map to the three bridge segments', () {
      final lines = <String>[];
      final timeline = _recordingTimeline(lines);

      expect(timeline.observeHelperLine(_readyLine), 'bridge.ready');
      expect(timeline.observeHelperLine(_tcpLine), 'bridge.tcp');
      expect(timeline.observeHelperLine(_monitorLine), 'bridge.readbackArmed');

      timeline.emitSummary();
      final marks = _marks(lines.single);
      for (final name in const [
        'bridge.ready',
        'bridge.tcp',
        'bridge.readbackArmed',
      ]) {
        expect(marks[name], matches(RegExp(r'^\+\d+ms$')), reason: name);
      }
      expect(lines.single, contains('src=helper'));
      expect(
        lines.single,
        matches(
          RegExp(
            r'bridge\.ready=\+\d+ms observed=stderrAt attempt=1',
          ),
        ),
      );
      expect(
        lines.single,
        matches(RegExp(r'bridge\.tcp=\+\d+ms observed=stderrAt attempt=1')),
      );
      expect(
        lines.single,
        matches(
          RegExp(
            r'bridge\.readbackArmed=\+\d+ms observed=stderrAt attempt=1',
          ),
        ),
      );
      // Helper-origin facts are named as observed-at-the-App, never as a
      // helper-side timestamp the helper does not emit.
      expect(
        RegExp('observed=stderrAt').allMatches(lines.single).length,
        3,
      );
    });

    test('the attempt from the spawning process is kept in the detail', () {
      final lines = <String>[];
      final timeline = _recordingTimeline(lines);
      expect(
        timeline.observeHelperLine(_readyLine, attempt: 3),
        'bridge.ready',
      );
      timeline.emitSummary();
      expect(
        lines.single,
        matches(
          RegExp(r'bridge\.ready=\+\d+ms observed=stderrAt attempt=3'),
        ),
      );
    });

    test('App-written, profile, queue and failure lines never mark', () {
      final lines = <String>[];
      final timeline = _recordingTimeline(lines);
      for (final line in _ignoredLines) {
        expect(
          timeline.observeHelperLine(line),
          isNull,
          reason: 'unexpected mark for "$line"',
        );
      }
      timeline.emitSummary();
      final marks = _marks(lines.single);
      for (final name in const [
        'bridge.ready',
        'bridge.tcp',
        'bridge.readbackArmed',
      ]) {
        expect(marks[name], 'absent', reason: name);
      }
      expect(lines, hasLength(1));
    });

    test('health-ready profile chatter is not a startup signal', () {
      // Negative control: the health parser does report these as ready, which
      // is exactly why a "health==ready" implementation would be wrong.
      expect(
        bridgeHealthFromLogLine('[Bridge] audio profile=shirt'),
        isNotNull,
      );
      expect(
        bridgeHealthFromLogLine('[Bridge] audio profile=shirt')!.isReady,
        isTrue,
      );
      expect(
        bridgeHealthFromLogLine(_ignoredLines.first),
        isNotNull,
      );
    });

    test('[Startup] lines never change bridge health', () {
      expect(
        bridgeHealthFromLogLine(
          '[Startup] origin=cold-start summaryAt=+5002ms helper.spawns=1 '
          'src=native native.statusItem=absent',
        ),
        isNull,
      );
      expect(
        bridgeHealthFromLogLine(
          '[Startup] origin=cold-start late=1 src=helper bridge.ready=+30ms',
        ),
        isNull,
      );
    });

    test('a wake-up monitor line keeps the first readback mark', () {
      final clock = _FakeClock();
      final lines = <String>[];
      final timeline = StartupTimeline(
        clock: clock.call,
        schedule: (_, _) {},
        sink: lines.add,
      );
      addTearDown(timeline.dispose);

      clock.now = const Duration(milliseconds: 100);
      expect(timeline.observeHelperLine(_readyLine), 'bridge.ready');
      clock.now = const Duration(milliseconds: 150);
      expect(timeline.observeHelperLine(_monitorLine), 'bridge.readbackArmed');
      clock.now = const Duration(seconds: 20);
      expect(
        timeline.observeHelperLine('[Bridge] monitor sleeping'),
        isNull,
      );
      clock.now = const Duration(seconds: 25);
      expect(timeline.observeHelperLine(_monitorLine), 'bridge.readbackArmed');
      timeline.emitSummary();
      final marks = _marks(lines.single);
      expect(marks['bridge.ready'], '+100ms');
      expect(marks['bridge.readbackArmed'], '+150ms');
    });
  });

  group('real BridgeService stderr wiring', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('startup_bridge_marks_');
    });

    tearDown(() {
      if (temp.existsSync()) {
        try {
          temp.deleteSync(recursive: true);
        } catch (_) {
          // A child may still hold the log; the root is unique per test.
        }
      }
    });

    /// Starts a helper that prints the three evidence lines. The completer is
    /// completed by the log sink once all three were read; the timeline
    /// listener runs synchronously right after `_log` in the same callback.
    BridgeService startHelper({
      required StartupTimeline? timeline,
      required List<String> logLines,
      required Completer<void> evidence,
    }) {
      final service = BridgeService.forTesting(
        launch: () => Process.start('/bin/sh', const ['-c', _stderrScript]),
        logSink: (line) {
          logLines.add(line);
          if (!evidence.isCompleted &&
              const {
                _readyLine,
                _tcpLine,
                _monitorLine,
              }.every(logLines.contains)) {
            evidence.complete();
          }
        },
        profileFile: File('${temp.path}/audio_profile.json'),
        logFile: File('${temp.path}/soundcore-bridge.log'),
      );
      addTearDown(service.stop);
      if (timeline != null) service.attachStartupTimeline(timeline);
      service.start();
      return service;
    }

    test('an attached timeline receives src=helper marks from real stderr', () async {
      final logLines = <String>[];
      final summaryLines = <String>[];
      final timeline = _recordingTimeline(summaryLines);
      final evidence = Completer<void>();
      startHelper(timeline: timeline, logLines: logLines, evidence: evidence);
      await evidence.future.timeout(const Duration(seconds: 10));
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      timeline.emitSummary();
      final marks = _marks(summaryLines.single);
      expect(marks['bridge.ready'], matches(RegExp(r'^\+\d+ms$')));
      expect(marks['bridge.tcp'], matches(RegExp(r'^\+\d+ms$')));
      expect(marks['bridge.readbackArmed'], matches(RegExp(r'^\+\d+ms$')));
      expect(summaryLines.single, contains('src=helper'));
      expect(
        RegExp('observed=stderrAt attempt=1').allMatches(summaryLines.single)
            .length,
        3,
        reason: 'the first spawn is attempt 1 for every line',
      );
    });

    test('the same stderr without attach leaves every bridge value absent', () async {
      final logLines = <String>[];
      final summaryLines = <String>[];
      final timeline = _recordingTimeline(summaryLines);
      final evidence = Completer<void>();
      // Deliberately no timeline attachment.
      startHelper(timeline: null, logLines: logLines, evidence: evidence);
      await evidence.future.timeout(const Duration(seconds: 10));
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      timeline.emitSummary();
      final marks = _marks(summaryLines.single);
      for (final name in const [
        'bridge.ready',
        'bridge.tcp',
        'bridge.readbackArmed',
      ]) {
        expect(marks[name], 'absent', reason: name);
      }
    });
  });
}
