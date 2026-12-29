import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../audio/audio_profile.dart';
import '../audio/pcm_tap.dart';
import '../state/app_settings_store.dart';
import 'bridge_health.dart';
import 'bridge_health_notify.dart';
import 'startup_timeline.dart';
import 'system_notification.dart';

/// The helper's argv contract: eight elements by default, in this order.
/// When idle sleep is enabled a ninth element `--monitor-idle-sleep` is
/// appended; the first eight stay identical.
///
/// `Process.start` does not go through a shell, so a path with spaces is
/// passed verbatim as one argument — no quoting or escaping is applied.
@visibleForTesting
List<String> buildBridgeHelperArgs({
  required String profileId,
  required String profileFile,
  required int parentPid,
  String host = '127.0.0.1',
  int port = 17890,
  bool monitorIdleSleep = false,
}) => <String>[
  '--tcp',
  '$host:$port',
  '--profile',
  profileId,
  '--profile-file',
  profileFile,
  '--parent-pid',
  '$parentPid',
  if (monitorIdleSleep) '--monitor-idle-sleep',
];

// ── Serialised asynchronous writer for a shared log file ────────────────

/// One serialised, asynchronous appender for a log file.
///
/// Lines are timestamped by the caller (the event instant) and queued here;
/// every drain writes the queued burst with a single file open, off the
/// caller's synchronous path. One writer exists per absolute path
/// ([logFileWriterFor]) because the shared bridge log is written by both
/// `BridgeService` and `logAppError`: two independent queues would interleave
/// and could rotate the same file concurrently.
class LogFileWriter {
  LogFileWriter(this.file, {this.maxBytes = defaultMaxBytes});

  /// A file already larger than this at the start of a write is rotated to
  /// `<path>.1`. Exactly this size still accepts one more line (the historical
  /// boundary contract).
  static const int defaultMaxBytes = 1024 * 1024;

  final File file;
  final int maxBytes;

  final List<String> _pending = <String>[];
  Future<void> _idle = Future<void>.value();
  bool _writing = false;
  int _size = -1; // -1: not measured yet (measured on the first write)

  /// Queues one line and returns a future that completes once it is on disk.
  ///
  /// The writer owns the terminator (`'$line\n'`), so a caller can never glue
  /// two records together by forgetting it. Never completes with an error:
  /// logging must not take the audio/UI path down.
  Future<void> append(String line) {
    _pending.add('$line\n');
    return _drain();
  }

  /// Completes when every line queued so far has been written.
  Future<void> flush() => _drain();

  Future<void> _drain() {
    if (_writing) return _idle; // the running loop also drains new lines
    _writing = true;
    final completer = Completer<void>();
    _idle = completer.future;
    unawaited(_run(completer));
    return completer.future;
  }

  Future<void> _run(Completer<void> completer) async {
    try {
      while (_pending.isNotEmpty) {
        final batch = _pending.join();
        _pending.clear();
        try {
          await _appendBatch(batch);
        } catch (_) {
          // One failed burst must not stop logging the next one.
        }
      }
    } finally {
      _writing = false;
      completer.complete();
    }
  }

  Future<void> _appendBatch(String batch) async {
    final bytes = utf8.encode(batch);
    await file.parent.create(recursive: true);
    if (_size < 0) {
      _size = await file.exists() ? await file.length() : 0;
    }
    if (_size > maxBytes) {
      try {
        // rename(2) replaces an existing `<path>.1` atomically, so the last
        // pre-rotation session survives exactly as it was.
        await file.rename('${file.path}.1');
      } catch (_) {
        // Rotation must never lose the new line: fall through and append.
      }
      _size = await file.exists() ? await file.length() : 0;
    }
    final sink = file.openWrite(mode: FileMode.append);
    try {
      sink.add(bytes);
      await sink.flush();
    } finally {
      await sink.close();
    }
    _size += bytes.length;
  }
}

/// One writer per absolute log path, created lazily.
///
/// Registration is per path (not per `BridgeService` instance) so the helper
/// stderr echo, the app error log and the startup summary are ordered and
/// rotate together.
final Map<String, LogFileWriter> _logWriters = <String, LogFileWriter>{};

LogFileWriter logFileWriterFor(File file) {
  final key = file.absolute.path;
  return _logWriters.putIfAbsent(key, () => LogFileWriter(file));
}

/// Decodes helper stderr as UTF-8 and splits it into lines.
///
/// Malformed byte sequences become U+FFFD instead of aborting the stream, so a
/// flawed error message on one line cannot stop later readiness lines from
/// being observed. Stream-level errors are forwarded to the listener.
Stream<String> decodeHelperStderr(Stream<List<int>> bytes) => bytes
    .transform(const Utf8Decoder(allowMalformed: true))
    .transform(const LineSplitter());

Future<AppSettings> _defaultTestSettingsLoader() async => const AppSettings();

/// Delivers the in-app bridge-unhealthy alert for [health].
///
/// Only states a surface would explain are delivered: a failed bridge or a
/// ready-but-limited bridge. The dedupe reason is [bridgeUnhealthyCause], so
/// the same cause stays quiet inside the facade's window while a different
/// cause can alert again. Delivery failures are swallowed: health observation
/// must never fail because a notification backend is unavailable.
void notifyBridgeUnhealthy(
  BridgeHealth health, {
  SystemNotifications? notifications,
}) {
  if (!health.needsExplanation) return;
  final reason = health.reason;
  if (reason == null) return;
  try {
    unawaited(
      (notifications ?? SystemNotifications.instance)
          .notify(
            AppNotificationKind.bridgeUnhealthy,
            title: reason,
            body: health.nextStep,
            reason: bridgeUnhealthyCause(health),
          )
          .catchError((Object _) {}),
    );
  } catch (_) {
    // Notification delivery must never escape into the health observer.
  }
}

/// Starts and supervises the bundled PCM → virtual-audio bridge.
///
/// The helper is a small Swift binary at `Contents/Resources/pcm2blackhole`.
/// It connects to PcmTap on 127.0.0.1:17890, so the app does not depend on a
/// terminal, `nc`, or any developer tools at runtime.
class BridgeService {
  BridgeService._()
    : _testLauncher = null,
      _retryBase = const Duration(seconds: 1),
      _logSink = null,
      _profileFileOverride = null,
      _helperPathOverride = null,
      _logFileOverride = null,
      _settingsLoader = AppSettingsStore.load,
      _healthNotifier = BridgeHealthNotifier(notify: notifyBridgeUnhealthy);

  /// Test seam: lets shutdown tests own the child process (e.g. `/bin/sleep`)
  /// without touching the bundled helper or TCP 17890.
  ///
  /// Without [launch] the service resolves the bundled helper exactly like
  /// production; [helperPath] replaces that lookup so the "helper not bundled"
  /// state is testable without depending on the test runner's executable path.
  /// [logFile] redirects the shared log (used by the startup-timeline tests)
  /// so they never touch the developer's real `~/Library/Logs` file.
  /// [settingsLoader] replaces the settings read used for the idle-sleep
  /// launch flag; its default never touches the persisted settings. Pass a
  /// [healthNotifier] to observe health transitions; the default does not
  /// deliver notifications, keeping tests isolated from the shared facade.
  @visibleForTesting
  BridgeService.forTesting({
    Future<Process> Function()? launch,
    Duration retryDelay = const Duration(seconds: 1),
    void Function(String message)? logSink,
    File? profileFile,
    String? helperPath,
    File? logFile,
    Future<AppSettings> Function()? settingsLoader,
    BridgeHealthNotifier? healthNotifier,
  }) : _testLauncher = launch,
       _retryBase = retryDelay,
       _logSink = logSink, // ignore: prefer_initializing_formals
       _profileFileOverride = profileFile,
       _helperPathOverride = helperPath,
       _logFileOverride = logFile,
       _settingsLoader = settingsLoader ?? _defaultTestSettingsLoader,
       _healthNotifier = healthNotifier; // ignore: prefer_initializing_formals

  static final BridgeService instance = BridgeService._();

  /// Test seam: when set, every instance without its own `profileFile` writes
  /// the audio profile here instead of `$HOME/...`.
  ///
  /// Production leaves this null. A test harness points it at a per-file
  /// isolated root, so a persisted-settings load or a menu-bar profile change
  /// through [instance] cannot write the developer's real
  /// `~/Library/Application Support/AnkerRecorder/audio_profile.json`.
  /// A [BridgeService.forTesting] caller that passes `profileFile` still wins.
  @visibleForTesting
  static File? debugProfileFileOverride;

  /// Observable health of the helper.
  ///
  /// Filled from the helper's stderr (see [bridgeHealthFromLogLine]); the app
  /// itself cannot tell "engine running" from "audio reaching soundcore Work", so
  /// only the helper's own ready/failure lines are authoritative.
  final ValueNotifier<BridgeHealth> _health = ValueNotifier<BridgeHealth>(
    const BridgeHealth.starting(),
  );

  ValueListenable<BridgeHealth> get health => _health;

  /// The app's own PCM listener state, attached from the production entry
  /// point before [start].
  ///
  /// Its bind outcome is a health precondition: while the listener is not
  /// ready no helper may run, and helper lines cannot make health look ready.
  /// A null source keeps the helper-only behaviour.
  ValueListenable<PcmTapState>? _pcmSource;
  VoidCallback? _pcmSourceListener;
  bool _sourceHold = false;
  int _spawnGeneration = 0;

  /// Attaches the listener state that gates the helper.
  ///
  /// Replaces any previous source and evaluates the new source's current
  /// state synchronously, so an already-failed bind is published without
  /// waiting for a later change.
  void attachPcmSource(ValueListenable<PcmTapState> source) {
    if (_shuttingDown) return;
    final previous = _pcmSource;
    final previousListener = _pcmSourceListener;
    if (previous != null && previousListener != null) {
      previous.removeListener(previousListener);
    }
    _pcmSource = source;
    _pcmSourceListener = _onPcmSourceChanged;
    source.addListener(_onPcmSourceChanged);
    _applyPcmSourceState();
  }

  void _onPcmSourceChanged() => _applyPcmSourceState();

  bool get _sourceReady {
    final source = _pcmSource;
    if (source == null) return true;
    final state = source.value;
    return state == PcmTapState.listening || state == PcmTapState.skipped;
  }

  bool get _maySpawn => !_shuttingDown && _sourceReady;

  BridgeHealth _sourceHoldHealth() =>
      _pcmSource?.value == PcmTapState.failed
      ? const BridgeHealth.tcpBindFailed()
      : const BridgeHealth.starting();

  /// Reacts to the listener state: holds the helper while it is not ready and
  /// restarts it once the listener binds again.
  void _applyPcmSourceState() {
    if (_shuttingDown || !_started) return;
    if (_sourceReady) {
      if (!_sourceHold) return;
      _sourceHold = false;
      _setHealth(const BridgeHealth.starting());
      _failures = 0;
      _requestSpawn();
      return;
    }
    _sourceHold = true;
    _spawnGeneration++;
    _retry?.cancel();
    _retry = null;
    final process = _process;
    _process = null;
    if (process != null) {
      _log('[Bridge] listener not bound; stopping helper');
      try {
        process.kill(ProcessSignal.sigterm);
      } catch (_) {
        // Already gone.
      }
      unawaited(
        process.exitCode
            .timeout(const Duration(milliseconds: 300))
            .then<void>(
              (_) {},
              onError: (Object _) {
                try {
                  process.kill(ProcessSignal.sigkill);
                } catch (_) {
                  // Already gone.
                }
              },
            ),
      );
    }
    _setHealth(_sourceHoldHealth());
  }

  Process? _process;
  Timer? _retry;
  int _failures = 0;
  bool _started = false;
  AudioProfile? _profile;

  /// A helper that dies sooner than this never proved it can run: the retry
  /// ladder must keep growing instead of resetting on every successful fork.
  /// `Process.start` succeeding only means the binary was executed.
  static const Duration _stableRun = Duration(seconds: 10);
  final Stopwatch _helperUptime = Stopwatch();

  final Future<Process> Function()? _testLauncher;
  final Duration _retryBase;
  final void Function(String message)? _logSink;
  final File? _profileFileOverride;
  final String? _helperPathOverride;
  final File? _logFileOverride;
  final Future<AppSettings> Function() _settingsLoader;
  final BridgeHealthNotifier? _healthNotifier;

  /// Cold-start diagnostics; attached from `main()` before [start].
  StartupTimeline? _startupTimeline;
  int _spawnAttempt = 0;

  bool _shuttingDown = false;
  Future<void>? _stopping;
  Future<void>? _spawnInFlight;
  bool _stderrErrorLogged = false;

  /// The bridge polls this file every 500 ms, so changing scenes does not
  /// restart the helper or interrupt audio.
  File get _profileFile =>
      _profileFileOverride ??
      debugProfileFileOverride ??
      File(
        '${Platform.environment['HOME']}/Library/Application Support/'
        'AnkerRecorder/audio_profile.json',
      );

  AudioProfile get profile => _profile ?? AudioProfile.shirt;

  Future<void> setProfile(AudioProfile profile) async {
    if (_profile == profile) return;
    _profile = profile;
    await _writeProfile();
  }

  /// Launch and the persisted-settings load can request a write at the same
  /// time. Serialise them so two writes never rename the same temp file.
  Future<void> _writes = Future<void>.value();

  /// Completes after every profile write queued so far has finished.
  ///
  /// A test harness awaits this in `tearDownAll` before deleting its per-file
  /// root; an in-flight write would otherwise recreate the parent directory
  /// after cleanup.
  @visibleForTesting
  Future<void> get debugProfileWritesIdle => _writes;

  Future<void> _writeProfile() {
    final next = _writes.then((_) => _writeProfileNow());
    _writes = next;
    return next;
  }

  Future<void> _writeProfileNow() async {
    try {
      final file = _profileFile;
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(
        jsonEncode({'profile': profile.id}),
        flush: true,
      );
      await temporary.rename(file.path);
    } catch (error) {
      _log('[Bridge] profile write failed: $error');
    }
  }

  /// Inside the app sandbox this lands in
  /// ~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/
  final File _logFile = File(
    '${Platform.environment['HOME']}/Library/Logs/soundcore-bridge.log',
  );

  /// The shared app/helper log file. Settings offers「打开」/「复制最近 50 行」
  /// so users do not have to find the sandbox container themselves.
  File get logFile => _logFileOverride ?? _logFile;

  /// Lazily attached: a `forTesting()` instance without a `logFile` override
  /// never logs to disk, so construction must not create the production file.
  LogFileWriter? _logWriter;

  LogFileWriter get _writer => _logWriter ??= logFileWriterFor(logFile);

  /// Completes when every line queued for [logFile] so far is on disk.
  ///
  /// [stop] awaits it so the last `[Bridge] stop:` lines survive a clean quit;
  /// tests await it instead of sleeping.
  Future<void> flushLog() => _writer.flush();

  void _log(String message) {
    // Health is interpreted synchronously and in stderr order; only the disk
    // part is queued.
    _observeHealth(message);
    final sink = _logSink;
    if (sink != null) {
      sink(message);
      return;
    }
    debugPrint(message);
    try {
      unawaited(
        _writer.append('${DateTime.now().toIso8601String()} $message'),
      );
    } catch (_) {
      // Logging must never take the audio path down.
    }
  }

  /// Wires the cold-start timeline into the helper stderr stream.
  ///
  /// Must be called before [start] so the first spawn's lines are counted.
  void attachStartupTimeline(StartupTimeline timeline) {
    _startupTimeline = timeline;
  }

  /// Release-visible sink used by [StartupTimeline].
  ///
  /// Goes through the same timestamped, 1 MB-rotated shared file as every
  /// other line; `[Startup]` matches no health anchor, so it cannot change the
  /// settings page / menu bar state.
  void logStartup(String line) => _log(line);

  void _setHealth(BridgeHealth next) {
    if (_health.value == next) return;
    _health.value = next;
    // Every real transition, helper- or listener-driven, reaches the alert
    // policy exactly once.
    _healthNotifier?.observe(next);
  }

  /// Every app- and helper-originated log line flows through here; unrelated
  /// lines (queue, DSP, profile writes) resolve to null and change nothing.
  /// [nextBridgeHealth] adds the cross-line context a single line cannot carry
  /// (driver failure + retry exit, microphone-permission degraded ready).
  void _observeHealth(String line) {
    // While the attached listener is not ready, helper lines are still logged
    // but must not replace the published bind/starting health.
    if (_pcmSource != null && !_sourceReady) return;
    final next = nextBridgeHealth(_health.value, line);
    if (next == _health.value) return;
    _setHealth(next);
  }

  /// Feeds one helper stderr line through the health interpreter.
  ///
  /// Tests inject lines here instead of spawning the bundled binary; the
  /// production path reaches the same parser through [_log].
  @visibleForTesting
  void handleLogLineForTesting(String line) => _observeHealth(line);

  void start() {
    if (!Platform.isMacOS) return;
    if (_shuttingDown) return;
    // A second start() would fork a second helper and reset a live 「正常」
    // state back to 「启动中」.
    if (_started) return;
    _started = true;
    if (_pcmSource != null && !_sourceReady) {
      _sourceHold = true;
      _setHealth(_sourceHoldHealth());
      return;
    }
    _setHealth(const BridgeHealth.starting());
    _requestSpawn();
  }

  /// Starts one spawn attempt and keeps its future visible to [stop].
  ///
  /// Called synchronously from [start] and the retry timer so the missing
  /// helper branch still fails before any await.
  void _requestSpawn() {
    if (!_maySpawn) return;
    final attempt = _spawn();
    _spawnInFlight = attempt;
    unawaited(
      attempt
          .catchError((Object error) {
            _log('[Bridge] start failed: $error');
            if (_maySpawn) _scheduleRetry();
          })
          .whenComplete(() {
            if (identical(_spawnInFlight, attempt)) _spawnInFlight = null;
          }),
    );
  }

  /// Stops supervising and terminates the helper.
  ///
  /// Idempotent and awaitable: the shutdown coordinator calls it on the way
  /// out, and a second call must not re-run the kill or re-schedule retries.
  /// The returned future also waits for the queued log lines of this shutdown,
  /// so a clean quit keeps its `[Bridge] stop:` record.
  Future<void> stop({Duration grace = const Duration(milliseconds: 300)}) =>
      _stopping ??= _stop(grace).whenComplete(flushLog);

  Future<void> _stop(Duration grace) async {
    // Set before cancelling/killing: `_onExit` runs synchronously from the
    // process exit future and must not schedule a retry for this stop.
    _shuttingDown = true;
    _retry?.cancel();
    _retry = null;
    final clock = Stopwatch()..start();
    Duration left() {
      final remaining = grace - clock.elapsed;
      return remaining.isNegative ? Duration.zero : remaining;
    }

    // A spawn that is still resolving `Process.start` must not escape the
    // stop. Wait within the same grace budget; if it finishes later it sees
    // `_shuttingDown` and kills the child itself.
    final spawning = _spawnInFlight;
    if (spawning != null) {
      try {
        await spawning.timeout(left());
      } on TimeoutException {
        // The late spawn self-terminates when it notices the shutdown.
      } catch (_) {
        // Spawn failures are logged by `_spawn`.
      }
    }

    final process = _process;
    _process = null;
    if (process == null) {
      _log('[Bridge] stop: idle');
      return;
    }
    try {
      process.kill(ProcessSignal.sigterm);
    } catch (error) {
      _log('[Bridge] stop: SIGTERM failed: $error');
    }
    try {
      await process.exitCode.timeout(left());
      _log('[Bridge] stop: helper exited');
    } on TimeoutException {
      _log('[Bridge] stop: SIGKILL after ${grace.inMilliseconds}ms');
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {
        // Already gone; nothing else to do.
      }
      // Return immediately after SIGKILL: the shutdown budget must not be
      // spent waiting for the kernel to confirm an exit we cannot veto.
    } catch (error) {
      _log('[Bridge] stop failed: $error');
    }
  }

  String? _helperPath() {
    final override = _helperPathOverride;
    // .../Contents/MacOS/D3200 Bridge -> .../Contents/Resources/...
    final contents = File(Platform.resolvedExecutable).parent.parent.path;
    final path = override ?? '$contents/Resources/pcm2blackhole';
    return File(path).existsSync() ? path : null;
  }

  Future<void> _spawn() async {
    if (!_maySpawn) return;
    final generation = _spawnGeneration;
    bool stale() => !_maySpawn || generation != _spawnGeneration;
    final launcher = _testLauncher;
    final helper = launcher == null ? _helperPath() : null;
    if (launcher == null && helper == null) {
      _log('[Bridge] helper not bundled; auto-start skipped');
      return;
    }
    try {
      await _writeProfile();
      if (stale()) return;
      _log('[Bridge] profile=${profile.id}');
      final attempt = ++_spawnAttempt;
      _startupTimeline?.noteHelperSpawn();
      final Process process;
      if (launcher != null) {
        // Test seam: never injects a real parent PID or helper arguments.
        if (stale()) return;
        process = await launcher();
      } else {
        // Read the idle-sleep preference once per spawn, after the bundled
        // helper is confirmed to exist and before it is started. Failures
        // fall back to always-on (the historical behavior).
        var monitorIdleSleep = false;
        try {
          monitorIdleSleep = (await _settingsLoader()).monitorSleepWhenIdle;
        } catch (_) {
          monitorIdleSleep = false;
        }
        if (stale()) return;
        final parentPid = pid;
        _log('[Bridge] helper args parent-pid=$parentPid');
        process = await Process.start(
          helper!,
          buildBridgeHelperArgs(
            profileId: profile.id,
            profileFile: _profileFile.path,
            parentPid: parentPid,
            monitorIdleSleep: monitorIdleSleep,
          ),
        );
      }
      if (stale()) {
        // stop() ran or the listener was held while the launch was in flight;
        // never leave an unsupervised helper behind. A child that ignores
        // SIGTERM gets a bounded fallback SIGKILL so it cannot linger.
        _log(
          _shuttingDown
              ? '[Bridge] helper started during shutdown; killing'
              : '[Bridge] listener not bound; stopping helper',
        );
        try {
          process.kill(ProcessSignal.sigterm);
        } catch (_) {
          // Already gone.
        }
        unawaited(
          process.exitCode
              .timeout(const Duration(milliseconds: 300))
              .then<void>(
                (_) {},
                onError: (Object _) {
                  try {
                    process.kill(ProcessSignal.sigkill);
                  } catch (_) {
                    // Already gone.
                  }
                },
              ),
        );
        return;
      }
      _process = process;
      _helperUptime
        ..reset()
        ..start();
      process.stdout.listen(
        (_) {},
        onError: (Object _, StackTrace _) {},
      );
      decodeHelperStderr(process.stderr).listen(
        (line) {
          // Capture the stderr-read instant *before* `_log` hands the line
          // to the shared log queue, so a slow/queued write can never
          // inflate the cold-start `bridge.*` marks.
          final observedAt = _startupTimeline?.elapsed;
          // Health first (the shared log owns that parse), then the
          // cold-start timeline. `attempt` is captured per process, so a
          // retry's line is distinguishable without overwriting the first
          // cold-start mark.
          _log(line);
          _startupTimeline?.observeHelperLine(
            line,
            attempt: attempt,
            observedAt: observedAt,
          );
        },
        onError: (Object error, StackTrace _) {
          if (_stderrErrorLogged) return;
          _stderrErrorLogged = true;
          _log('[Bridge] stderr decode error: ${error.runtimeType}');
        },
      );
      unawaited(process.exitCode.then((code) => _onExit(process, code)));
    } catch (error) {
      // A launch superseded by a listener hold and recovery is inert: the
      // replacement helper owns the bridge. While no helper may run (held or
      // shutting down) the failure is still logged, without retrying.
      if (generation != _spawnGeneration && _maySpawn) return;
      _log('[Bridge] start failed: $error');
      if (_maySpawn && generation == _spawnGeneration) _scheduleRetry();
    }
  }

  void _onExit(Process process, int code) {
    if (!identical(_process, process)) return;
    if (_shuttingDown) return;
    _process = null;
    final uptime = _helperUptime.elapsed;
    _helperUptime.stop();
    if (uptime >= _stableRun) _failures = 0;
    _log('[Bridge] helper exited (code $code) after ${uptime.inSeconds}s');
    if (_maySpawn) _scheduleRetry();
  }

  void _scheduleRetry() {
    if (!_maySpawn) return;
    _retry?.cancel();
    final shift = _failures > 5 ? 5 : _failures;
    _failures++;
    _retry = Timer(_retryBase * (1 << shift), _requestSpawn);
  }
}
