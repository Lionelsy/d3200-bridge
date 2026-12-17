import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// One measurement of [TranscriptStore.loadResult].
///
/// The durations come from a monotonic [Stopwatch], never from wall-clock
/// differences: an NTP correction or a manual clock change during startup must
/// not turn a load into a negative or huge segment.
@immutable
class TranscriptLoadTiming {
  const TranscriptLoadTiming({
    required this.total,
    required this.read,
    required this.decode,
    required this.bytes,
    required this.ok,
  });

  /// Whole `loadResult()` call: path resolution, exists/length stat, read,
  /// JSON parse and decode.
  final Duration total;

  /// `file.readAsString()`.
  final Duration read;

  /// `jsonDecode()` plus `decode()` (including the failure path).
  final Duration decode;

  /// `file.length()` at read time; 0 when the file is missing.
  final int bytes;

  /// The caller-visible fail-closed flag; unchanged from `loadResult()`.
  final bool ok;
}

/// Reports one finished [TranscriptStore.loadResult].
typedef TranscriptLoadTimingSink = void Function(TranscriptLoadTiming timing);

/// Starts [callback] once after [delay].
///
/// Tests replace this with a recorder so no real timer is left behind. The
/// production starter returns nothing; dispose() cancels the real timer it
/// starts internally.
typedef StartupSchedule =
    void Function(Duration delay, void Function() callback);

enum _StartupSide { native, dart, helper }

class _Segment {
  const _Segment(this.name, this.side);

  final String name;
  final _StartupSide side;
}

class _Mark {
  const _Mark(this.value, this.side);

  final String value;
  final _StartupSide side;
}

/// Cold-start measurement, deliberately diagnostic only.
///
/// One `[Startup]` summary line is written after [summaryDelay] (5 s in
/// production) instead of a line per stage: several stages can be missing on a
/// silent start and a per-stage log would either lie about them or flood the
/// shared log. Every stage is one token in that line:
///
/// ```
/// [Startup] origin=cold-start summaryAt=+5002ms helper.spawns=1
///   src=native native.statusItem=-41ms
///   src=dart dart.main=+0ms dart.firstSnapshot=+820ms dart.firstFrame=+930ms
///     dart.transcriptsLoad=+120ms total=+120ms read=+4ms decode=+116ms
///     bytes=2048 ok=true
///   src=helper bridge.ready=+1500ms observed=stderrAt attempt=1
///     bridge.tcp=+1520ms observed=stderrAt attempt=1
///     bridge.readbackArmed=absent
/// ```
///
/// Rules that keep the measurement honest:
///  * `ms` is elapsed monotonic time since this object was constructed, which
///    is the moment Dart `main()` starts measuring. A negative value is valid
///    only for `native.statusItem` (the status item predates Dart).
///  * The first value of a stage wins. A retry/restart can never move it.
///  * A stage that never arrived by summary time is `absent`; every stage that
///    arrives later gets its own `late=1` line. A 30 s helper stall while
///    coreaudiod reinitialises a freshly replaced driver can therefore show
///    `bridge.ready`, `bridge.tcp` and `bridge.readbackArmed` all arriving
///    after the summary instead of only recording the first one.
///  * `bridge.readbackArmed` means the monitor tap was installed and
///    `monitor listening` was logged — it is not proof that the tap has
///    delivered a sample or that a first readback succeeded.
///  * Marking is memory-only. The single write entry points are [emitSummary]
///    and the per-stage late lines, so the 50 Hz PCM path can never create a
///    log storm.
///  * `bridge.*` values are helper-origin facts observed when the App reads
///    its stderr ([observed]=stderrAt), not helper-side timestamps.
class StartupTimeline {
  StartupTimeline({
    this.summaryDelay = const Duration(seconds: 5),
    Duration Function()? clock,
    StartupSchedule? schedule,
    void Function(String line)? sink,
  }) : _clock = clock ?? _stopwatchClock(),
       // ignore: prefer_initializing_formals
       _sink = sink {
    if (schedule == null) {
      _timer = Timer(summaryDelay, emitSummary);
    } else {
      schedule(summaryDelay, emitSummary);
    }
  }

  /// How long after construction the summary line is written.
  final Duration summaryDelay;

  final Duration Function() _clock;
  final void Function(String line)? _sink;

  Timer? _timer;
  bool _disposed = false;
  bool _summaryEmitted = false;
  int _helperSpawns = 0;

  /// Fixed order and origin of every segment. Listing them up front is what
  /// makes a missing stage `absent` instead of silently omitted.
  static const List<_Segment> _segments = <_Segment>[
    _Segment('native.statusItem', _StartupSide.native),
    _Segment('dart.main', _StartupSide.dart),
    _Segment('dart.firstSnapshot', _StartupSide.dart),
    _Segment('dart.firstFrame', _StartupSide.dart),
    _Segment('bridge.ready', _StartupSide.helper),
    _Segment('bridge.tcp', _StartupSide.helper),
    _Segment('bridge.readbackArmed', _StartupSide.helper),
    _Segment('dart.transcriptsLoad', _StartupSide.dart),
  ];

  /// name → already formatted value (first value wins). Kept even after the
  /// summary so a late duplicate cannot move the record.
  final Map<String, _Mark> _values = <String, _Mark>{};

  static Duration Function() _stopwatchClock() {
    // A single Stopwatch shared by every call; it is monotonic and unaffected
    // by wall-clock changes.
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsed;
  }

  static String _format(Duration elapsed) {
    final ms = elapsed.inMilliseconds;
    final sign = ms < 0 ? '-' : '+';
    return '$sign${ms.abs()}ms';
  }

  _Segment? _segmentNamed(String name) {
    for (final segment in _segments) {
      if (segment.name == name) return segment;
    }
    return null;
  }

  static _StartupSide? _sideNamed(String? name) {
    if (name == null) return null;
    for (final side in _StartupSide.values) {
      if (side.name == name) return side;
    }
    return null;
  }

  /// Elapsed monotonic time since construction.
  Duration get elapsed => _clock();

  /// Records [name] at the current monotonic instant.
  ///
  /// Unknown names are ignored: this is a fixed cold-start vocabulary, not a
  /// general log API. [src] overrides the segment's default origin (it must be
  /// `native`, `dart` or `helper`); [detail] is appended verbatim as extra
  /// key=value tokens.
  void mark(String name, {String? src, String? detail}) {
    if (_disposed) return;
    final segment = _segmentNamed(name);
    if (segment == null) return;
    _record(segment, _clock(), detail, src: _sideNamed(src));
  }

  /// Records [name] at an explicit [at] instant on the same clock as [elapsed].
  ///
  /// [at] is recorded verbatim: a caller that already measured the instant
  /// (for example the moment a helper line was read, before it was logged)
  /// keeps that value instead of folding in the time spent since. A negative
  /// value is not clamped; it is only truthful for an instant that predates
  /// this object, which is the native status item's case.
  void markAt(
    String name,
    Duration at, {
    String? src,
    String? detail,
  }) {
    if (_disposed) return;
    final segment = _segmentNamed(name);
    if (segment == null) return;
    _record(segment, at, detail, src: _sideNamed(src));
  }

  /// Records [name] as [agoMs] milliseconds in the past.
  ///
  /// Used for the native status-item query, whose reply is a duration measured
  /// on the native side.
  void markAgo(String name, num agoMs, {String? src, String? detail}) {
    if (_disposed) return;
    if (!agoMs.isFinite) return;
    final segment = _segmentNamed(name);
    if (segment == null) return;
    final ago = Duration(microseconds: (agoMs * 1000).round());
    _record(segment, _clock() - ago, detail, src: _sideNamed(src));
  }

  /// Records the native `statusItemAgoMs` reply. Non-numeric or absent values
  /// leave the segment unmarked (the summary then reports `absent`).
  ///
  /// [requestedAt] is the query-send instant in [elapsed] terms. The native
  /// value is measured at install time, so the reply should be subtracted from
  /// when the query was sent, not when it arrived — otherwise channel RTT would
  /// be folded into the segment.
  void markNativeStatusItemAt(num? agoMs, {Duration? requestedAt}) {
    if (agoMs == null || !agoMs.isFinite) return;
    final segment = _segmentNamed('native.statusItem');
    if (segment == null) return;
    final ago = Duration(microseconds: (agoMs * 1000).round());
    _record(
      segment,
      (requestedAt ?? _clock()) - ago,
      null,
      src: _StartupSide.native,
    );
  }

  /// Records a finished transcript load. The mark value is when the load
  /// finished (relative to startup); the duration breakdown is appended so the
  /// expensive half (read vs decode) is visible without moving the parse.
  void markTranscripts(TranscriptLoadTiming timing) {
    if (_disposed) return;
    final segment = _segmentNamed('dart.transcriptsLoad');
    if (segment == null) return;
    final detail =
        'total=${_format(timing.total)} '
        'read=${_format(timing.read)} '
        'decode=${_format(timing.decode)} '
        'bytes=${timing.bytes} ok=${timing.ok}';
    _record(segment, _clock(), detail, src: _StartupSide.dart);
  }

  /// Maps one helper stderr line to a `bridge.*` segment.
  ///
  /// Only the helper's own evidence lines are accepted. Lines the App writes
  /// (`[Bridge] profile=`, `helper args`), profile/queue chatter and failure
  /// lines all return null — the bridge health parser owns those, and a retry
  /// must not look like a fresh cold-start mark. The returned name is the
  /// segment recorded, or null.
  ///
  /// [observedAt] is the instant the App *read* the line, captured before the
  /// shared-log write. Passing the post-log clock would fold the logging cost
  /// into `bridge.*`.
  String? observeHelperLine(
    String line, {
    int attempt = 1,
    Duration? observedAt,
  }) {
    final text = line.trimRight();
    final String name;
    if (text.startsWith('pcm2blackhole ready:')) {
      name = 'bridge.ready';
    } else if (text.startsWith('[Bridge] connected to')) {
      name = 'bridge.tcp';
    } else if (text.startsWith('[Bridge] monitor listening on')) {
      name = 'bridge.readbackArmed';
    } else {
      return null;
    }
    final detail = 'observed=stderrAt attempt=$attempt';
    if (observedAt != null) {
      markAt(name, observedAt, src: 'helper', detail: detail);
    } else {
      mark(name, src: 'helper', detail: detail);
    }
    return name;
  }

  /// Counts a helper process launch, including supervised retries. Printed as
  /// `helper.spawns=N` so a restart is visible without overwriting a stage.
  void noteHelperSpawn() {
    if (_disposed) return;
    _helperSpawns++;
  }

  /// Writes the one summary line. Safe to call multiple times; only the first
  /// call writes. The production timer calls this, tests call it explicitly.
  void emitSummary() {
    if (_disposed || _summaryEmitted) return;
    _summaryEmitted = true;
    _timer?.cancel();
    _timer = null;
    _write(_summaryLine());
  }

  void _record(
    _Segment segment,
    Duration elapsed,
    String? detail, {
    _StartupSide? src,
  }) {
    if (_disposed) return;
    if (_values.containsKey(segment.name)) return;
    final value = detail == null
        ? _format(elapsed)
        : '${_format(elapsed)} $detail';
    final side = src ?? segment.side;
    _values[segment.name] = _Mark(value, side);
    if (!_summaryEmitted) return;
    // Every stage that misses the 5 s deadline still gets its own late line,
    // so a slow helper does not lose bridge.tcp/readbackArmed
    // behind the first late mark. First-value-wins above bounds this to one
    // line per stage.
    _write(
      '[Startup] origin=cold-start late=1 src=${side.name} '
      '${segment.name}=$value',
    );
  }

  String _summaryLine() {
    final buffer = StringBuffer(
      '[Startup] origin=cold-start summaryAt=${_format(_clock())} '
      'helper.spawns=$_helperSpawns',
    );
    for (final side in _StartupSide.values) {
      buffer.write(' src=${side.name}');
      for (final segment in _segments) {
        final mark = _values[segment.name];
        final markSide = mark?.side ?? segment.side;
        if (markSide != side) continue;
        buffer.write(' ${segment.name}=${mark?.value ?? 'absent'}');
      }
    }
    return buffer.toString();
  }

  void _write(String line) {
    final sink = _sink;
    if (sink == null) return;
    try {
      sink(line);
    } catch (_) {
      // Observability must never take startup down.
    }
  }

  /// Cancels the pending summary. Every constructed timeline must eventually
  /// be disposed (tests included) so no timer leaks into the next test.
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}

/// Asks the native side when the `NSStatusItem` was installed.
///
/// The native handler lives in `MainFlutterWindow.awakeFromNib` before
/// `flutterEngine.run`, so the first Dart query normally succeeds. A missing or
/// malformed reply only leaves `native.statusItem` absent; it must never throw
/// into `main()` or block startup.
Future<void> queryNativeStartup(
  StartupTimeline timeline, {
  MethodChannel? channel,
}) async {
  const defaultChannel = MethodChannel('soundcore/startup');
  final requestedAt = timeline.elapsed;
  try {
    final reply = await (channel ?? defaultChannel)
        .invokeMethod<Object?>('statusItem');
    if (reply is! Map) return;
    if (reply['installed'] == false) return;
    final agoMs = reply['statusItemAgoMs'];
    if (agoMs is num) {
      timeline.markNativeStatusItemAt(agoMs, requestedAt: requestedAt);
    }
  } on MissingPluginException {
    // Headless tests / an older host: no native startup channel.
  } catch (_) {
    // A startup measurement must never break startup.
  }
}

/// Registers a one-shot post-frame callback that marks `dart.firstFrame`.
///
/// A silent start (`silentStart=true`) may order the window out before a frame
/// is produced; in that case the summary reports `absent` and that is the
/// truthful result, not a hang.
void markFirstFrameOnNextFrame(StartupTimeline timeline) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    timeline.mark('dart.firstFrame');
  });
  // runApp already scheduled the warm-up frame, so this is a no-op in
  // production. A bare widget test has no scheduled frame, and pump() would
  // then never run post-frame callbacks; ask for exactly one.
  final binding = WidgetsBinding.instance;
  if (!binding.hasScheduledFrame) binding.scheduleFrame();
}
