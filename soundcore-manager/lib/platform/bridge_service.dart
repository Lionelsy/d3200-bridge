import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../audio/audio_profile.dart';
import 'bridge_health.dart';
import 'startup_timeline.dart';

/// The helper's argv contract: exactly eight elements, in this order.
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
}) => <String>[
  '--tcp',
  '$host:$port',
  '--profile',
  profileId,
  '--profile-file',
  profileFile,
  '--parent-pid',
  '$parentPid',
];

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
      _logFileOverride = null;

  /// Test seam: lets shutdown tests own the child process (e.g. `/bin/sleep`)
  /// without touching the bundled helper or TCP 17890.
  ///
  /// Without [launch] the service resolves the bundled helper exactly like
  /// production; [helperPath] replaces that lookup so the "helper not bundled"
  /// state is testable without depending on the test runner's executable path.
  /// [logFile] redirects the shared log (used by the startup-timeline tests)
  /// so they never touch the developer's real `~/Library/Logs` file.
  @visibleForTesting
  BridgeService.forTesting({
    Future<Process> Function()? launch,
    Duration retryDelay = const Duration(seconds: 1),
    void Function(String message)? logSink,
    File? profileFile,
    String? helperPath,
    File? logFile,
  }) : _testLauncher = launch,
       _retryBase = retryDelay,
       _logSink = logSink, // ignore: prefer_initializing_formals
       _profileFileOverride = profileFile,
       _helperPathOverride = helperPath,
       _logFileOverride = logFile;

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

  /// Cold-start diagnostics; attached from `main()` before [start].
  StartupTimeline? _startupTimeline;
  int _spawnAttempt = 0;

  bool _shuttingDown = false;
  Future<void>? _stopping;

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

  void _log(String message) {
    _observeHealth(message);
    final sink = _logSink;
    if (sink != null) {
      sink(message);
      return;
    }
    debugPrint(message);
    final file = logFile;
    try {
      file.parent.createSync(recursive: true);
      if (file.existsSync() && file.lengthSync() > 1024 * 1024) {
        file.writeAsStringSync('');
      }
      file.writeAsStringSync(
        '${DateTime.now().toIso8601String()} $message\n',
        mode: FileMode.append,
        flush: true,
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
  }

  /// Every app- and helper-originated log line flows through here; unrelated
  /// lines (queue, DSP, profile writes) resolve to null and change nothing.
  /// [nextBridgeHealth] adds the cross-line context a single line cannot carry
  /// (driver failure + retry exit, microphone-permission degraded ready).
  void _observeHealth(String line) {
    _setHealth(nextBridgeHealth(_health.value, line));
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
    _setHealth(const BridgeHealth.starting());
    unawaited(_spawn());
  }

  /// Stops supervising and terminates the helper.
  ///
  /// Idempotent and awaitable: the shutdown coordinator calls it on the way
  /// out, and a second call must not re-run the kill or re-schedule retries.
  Future<void> stop({Duration grace = const Duration(milliseconds: 300)}) =>
      _stopping ??= _stop(grace);

  Future<void> _stop(Duration grace) async {
    // Set before cancelling/killing: `_onExit` runs synchronously from the
    // process exit future and must not schedule a retry for this stop.
    _shuttingDown = true;
    _retry?.cancel();
    _retry = null;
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
      await process.exitCode.timeout(grace);
      _log('[Bridge] stop: helper exited');
    } on TimeoutException {
      _log('[Bridge] stop: SIGKILL after ${grace.inMilliseconds}ms');
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {
        // Already gone; nothing else to do.
      }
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
    if (_shuttingDown) return;
    final launcher = _testLauncher;
    final helper = launcher == null ? _helperPath() : null;
    if (launcher == null && helper == null) {
      _log('[Bridge] helper not bundled; auto-start skipped');
      return;
    }
    try {
      await _writeProfile();
      if (_shuttingDown) return;
      _log('[Bridge] profile=${profile.id}');
      final attempt = ++_spawnAttempt;
      _startupTimeline?.noteHelperSpawn();
      final Process process;
      if (launcher != null) {
        // Test seam: never injects a real parent PID or helper arguments.
        process = await launcher();
      } else {
        final parentPid = pid;
        _log('[Bridge] helper args parent-pid=$parentPid');
        process = await Process.start(
          helper!,
          buildBridgeHelperArgs(
            profileId: profile.id,
            profileFile: _profileFile.path,
            parentPid: parentPid,
          ),
        );
      }
      if (_shuttingDown) {
        // stop() ran while Process.start was in flight; never leave an
        // unsupervised helper behind.
        _log('[Bridge] helper started during shutdown; killing');
        try {
          process.kill(ProcessSignal.sigterm);
        } catch (_) {
          // Already gone.
        }
        return;
      }
      _process = process;
      _helperUptime
        ..reset()
        ..start();
      process.stdout.listen((_) {});
      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            // Capture the stderr-read instant *before* `_log` performs its
            // synchronous `flush: true` write, so the cold-start timeline
            // measures the pipe/read delay instead of disk latency.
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
          });
      unawaited(process.exitCode.then(_onExit));
    } catch (error) {
      _log('[Bridge] start failed: $error');
      if (!_shuttingDown) _scheduleRetry();
    }
  }

  void _onExit(int code) {
    if (_shuttingDown) return;
    _process = null;
    final uptime = _helperUptime.elapsed;
    _helperUptime.stop();
    if (uptime >= _stableRun) _failures = 0;
    _log('[Bridge] helper exited (code $code) after ${uptime.inSeconds}s');
    _scheduleRetry();
  }

  void _scheduleRetry() {
    if (_shuttingDown) return;
    _retry?.cancel();
    final shift = _failures > 5 ? 5 : _failures;
    _failures++;
    _retry = Timer(_retryBase * (1 << shift), _spawn);
  }
}
