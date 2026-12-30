import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'audio/audio_profile.dart';
import 'audio/live_level_meter.dart';
import 'l10n/app_l10n.dart';
import 'l10n/app_locale_binding.dart';
import 'l10n/menu_bar_localization.dart';
import 'platform/app_shutdown.dart';
import 'platform/asr_service.dart';
import 'platform/bridge_health_wiring.dart';
import 'platform/bridge_service.dart';
import 'platform/menu_bar_presenter.dart';
import 'platform/startup_timeline.dart';
import 'platform/transcription_engine_service.dart';
import 'state/app_settings_store.dart';
import 'state/menu_bar_snapshot.dart';
import 'state/recorder_controller.dart';
import 'state/transcript_store.dart';
import 'theme/app_theme.dart';
import 'theme/app_tokens.dart';
import 'ui/shell.dart';

/// Held at top level so listeners are not garbage collected. The native
/// `applicationShouldTerminate` hook is the primary path; this is a second
/// line of defence if that hook is ever bypassed.
final List<AppLifecycleListener> _exitListeners = [];

/// Top-level reference: a local would let the presenter be garbage collected
/// and silently stop the menu-bar snapshots. It is intentionally never read.
// ignore: unused_element
MenuBarPresenter? _menuBarPresenter;

/// Top-level reference: a local would let the live-level forwarder be garbage
/// collected and stop the popover's level history. It is intentionally never
/// read.
// ignore: unused_element
MenuBarLiveLevelForwarder? _menuBarLiveLevelForwarder;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // `dart.main` is the first mark after the binding exists; every other Dart
  // segment is measured from here. The native status item was installed before
  // this isolate started, so its query can legitimately be negative.
  final startup = StartupTimeline(
    sink: BridgeService.instance.logStartup,
  )..mark('dart.main', src: 'dart');
  // Asks the native `soundcore/startup` channel for `statusItemAgoMs`.
  // Non-blocking: a missing handler leaves native.statusItem absent and must
  // never delay BLE setup or runApp.
  unawaited(queryNativeStartup(startup));
  final startupDark =
      WidgetsBinding.instance.platformDispatcher.platformBrightness ==
      Brightness.dark;
  final startupColors = startupDark
      ? AppThemeColors.dark
      : AppThemeColors.light;
  SystemChrome.setSystemUIOverlayStyle(
    SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: startupDark
          ? Brightness.light
          : Brightness.dark,
      statusBarBrightness: startupDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: startupColors.bgWindow,
      systemNavigationBarIconBrightness: startupDark
          ? Brightness.light
          : Brightness.dark,
    ),
  );
  // Measure the unawaited transcript load without making it a startup
  // dependency: the sink only records a timeline mark in memory.
  TranscriptStore.loadTimingSink = startup.markTranscripts;
  final l10nBootstrap = bootstrapAppL10n(
    loadPreference: () async => (await AppSettingsStore.load()).appLocale,
  );
  final controller = RecorderController();
  final bridgeHealthRelease = BridgeHealthRelease();
  final shutdown = AppShutdownCoordinator(
    target: RecorderShutdownTarget(
      isRecordingOrPaused: () => controller.shutdownMayNeedStop,
      stopRecord: controller.stopRecord,
      // Shutdown must be able to leave BLE even if the stop handshake raced:
      // `disconnect()` itself refuses while a take is still open.
      disconnect: controller.forceDisconnect,
      stopScan: controller.stopScan,
      enterConnectingPhase: () => controller.phase = AppPhase.connecting,
      isConnected: () => controller.connected,
      changes: controller,
      autoDeleteEnabled: () => controller.autoDeleteDeviceRecordings,
      // Direct field write (memory only): the public setter clears pending
      // device-delete ids and persists settings, which must not happen here.
      setAutoDeleteEnabled: (enabled) =>
          controller.autoDeleteDeviceRecordings = enabled,
      leaveDeviceHotspot: controller.leaveDeviceHotspot,
      log: debugPrint,
    ),
    stopBridge: () async {
      bridgeHealthRelease.dispose();
      await BridgeService.instance.stop();
    },
    stopAsr: () async {
      await Future.wait<void>(<Future<void>>[
        AsrService.instance.stop(),
        TranscriptionEngineService.instance.stop(),
      ]);
    },
    log: debugPrint,
  );
  final shellRequests = ShellNavigationRequests();
  _registerMenuBarChannel(controller, shutdown, shellRequests);
  if (defaultTargetPlatform == TargetPlatform.macOS) {
    // The first native menu-bar table must carry the resolved locale (not the
    // default zh table), so wait for the bootstrap started above before the
    // presenter can emit its first snapshot.
    await l10nBootstrap;
    await pushMenuBarLocalization();
    _menuBarPresenter = MenuBarPresenter(
      source: controller,
      snapshot: () => MenuBarSnapshot.fromController(controller),
      sink: (json) => pushMenuBarSnapshot(json, startup),
    )..start();
    _menuBarLiveLevelForwarder = MenuBarLiveLevelForwarder(controller);
  }
  final bridge = BridgeService.instance;
  // Attach before start: the first helper stderr lines are the bridge.*
  // segments, and the attempt counter starts at spawn 1.
  BridgeService.instance.attachStartupTimeline(startup);
  bridge.attachPcmSource(controller.pcmTapState);
  bridge.start();
  // Push the current state, then keep following the helper: failure lines
  // (missing driver, engine start, exit) must reach the settings page and the
  // menu bar without a restart. `start()` cannot emit a newer value between
  // these two lines — spawn runs asynchronously, and the synchronous
  // 「helper not bundled」 failure is already captured by the push below.
  bridgeHealthRelease.retain(wireBridgeHealth(bridge.health, controller));
  // The default-input watch is independent of the bridge health: the native
  // side pushes status changes (with a 60 s fallback poll), and Home/Settings
  // read the result from the controller. Started before the first frame so
  // the notice is not a flash.
  unawaited(controller.startAudioInputMonitoring());
  // Headless test hook: lets packaging tests start the device recording the
  // same way the menu bar item does.
  if (Platform.environment['SOUNDCORE_AUTORECORD'] == '1') {
    unawaited(controller.requestRecordingFromShortcut());
  }
  runApp(SoundcoreManagerApp(
    controller: controller,
    bridgeHealthRelease: bridgeHealthRelease,
    shellRequests: shellRequests,
  ));
  // The frame callback is registered only after runApp; a silent start may
  // never produce a frame, in which case the summary reports absent.
  markFirstFrameOnNextFrame(startup);
  _exitListeners.add(
    AppLifecycleListener(
      onExitRequested: () async {
        await shutdown.handleShutdownCall();
        bridgeHealthRelease.dispose();
        return AppExitResponse.exit;
      },
    ),
  );
}

/// Pushes one menu-bar snapshot to the native status item.
///
/// Public because `main()` wires the presenter to it. `dart.firstSnapshot` is
/// marked only after the channel call succeeds; a failed first attempt leaves
/// it absent until a retry delivers.
Future<void> pushMenuBarSnapshot(
  Map<String, Object?> json,
  StartupTimeline timeline,
) async {
  await const MethodChannel(
    'soundcore/menubar',
  ).invokeMethod<void>('updateSnapshot', json);
  timeline.mark('dart.firstSnapshot', src: 'dart');
}

/// Wire name of the menu-bar popover theme for a [ThemeMode].
String menuBarThemeModeName(ThemeMode mode) => mode.name;

/// Pushes the menu-bar popover theme mode to the native side.
///
/// Best-effort like the snapshot and localization pushes: channel failures
/// (including a missing plugin in tests) are logged and swallowed.
Future<void> pushMenuBarThemeMode(String mode) async {
  try {
    await const MethodChannel(
      'soundcore/menubar',
    ).invokeMethod<void>('updateThemeMode', mode);
  } catch (error) {
    debugPrint('[MenuBar] theme mode push failed: $error');
  }
}

/// Routes a `soundcore/menubar` call. The shutdown branch must *return* the
/// cleanup future: the platform channel only replies to the native side after
/// the handler's future completes.
@visibleForTesting
Future<dynamic> Function(MethodCall call) buildMenuBarCallHandler({
  required Future<void> Function() startRecording,
  required Future<void> Function() pauseRecording,
  required Future<void> Function() stopRecording,
  required void Function(AudioProfile profile) setAudioProfile,
  required AppShutdownCoordinator shutdown,
  Future<void> Function()? resumeRecording,
  Future<void> Function()? disconnectDevice,
  Future<void> Function(String id)? connectDevice,
  Future<void> Function()? connectBoundDevice,
  Future<void> Function()? startScan,
  Future<void> Function()? stopScan,
  Future<void> Function()? bindDevice,
  Future<void> Function()? unbindDevice,
  void Function()? openSettings,
}) {
  return (call) {
    if (call.method == AppShutdownCoordinator.shutdownMethod) {
      return handleMenuBarShutdownCall(call, shutdown.handleShutdownCall);
    }
    return switch (call.method) {
      'startRecording' => startRecording(),
      'pauseRecording' => pauseRecording(),
      'stopRecording' => stopRecording(),
      'setAudioProfile' => Future<void>.sync(
        () => setAudioProfile(AudioProfile.parse(call.arguments as String?)),
      ),
      'resumeRecording' => resumeRecording?.call() ?? Future<void>.value(),
      'disconnectDevice' => disconnectDevice?.call() ?? Future<void>.value(),
      'connectDevice' => _invokeConnectDevice(connectDevice, call.arguments),
      'connectBoundDevice' =>
        connectBoundDevice?.call() ?? Future<void>.value(),
      'startScan' => startScan?.call() ?? Future<void>.value(),
      'stopScan' => stopScan?.call() ?? Future<void>.value(),
      'bindDevice' => bindDevice?.call() ?? Future<void>.value(),
      'unbindDevice' => unbindDevice?.call() ?? Future<void>.value(),
      'openSettings' => _openSettingsCall(openSettings),
      _ => Future<void>.value(),
    };
  };
}

/// `openSettings` is raised by the menu-bar gear. `Future.sync` turns a
/// throwing callback into a failed future, like the other arms; without a
/// callback it is a no-op.
Future<void> _openSettingsCall(void Function()? openSettings) {
  return Future<void>.sync(() {
    openSettings?.call();
  });
}

/// `connectDevice` carries a device id; anything else is a no-op so a
/// malformed native call can never reach the controller.
Future<void> _invokeConnectDevice(
  Future<void> Function(String id)? connectDevice,
  Object? arguments,
) {
  final id = arguments;
  if (id is! String) return Future<void>.value();
  return connectDevice?.call(id) ?? Future<void>.value();
}

/// Handles the native pre-termination request.
///
/// Returns the cleanup future itself (not `true`): replying early would let
/// the process die before the recorder stops. `shutdown()` always resolves to
/// `true`, so the channel reply is `true` even when cleanup failed.
Future<dynamic> handleMenuBarShutdownCall(
  MethodCall call,
  Future<bool> Function() shutdown,
) {
  if (call.method != AppShutdownCoordinator.shutdownMethod) {
    throw MissingPluginException('${call.method} is not a shutdown call');
  }
  return shutdown();
}

/// Menu bar commands from the native NSStatusItem.
void _registerMenuBarChannel(
  RecorderController controller,
  AppShutdownCoordinator shutdown,
  ShellNavigationRequests shellRequests,
) {
  if (defaultTargetPlatform != TargetPlatform.macOS) return;
  const channel = MethodChannel('soundcore/menubar');
  channel.setMethodCallHandler(
    buildMenuBarCallHandler(
      startRecording: controller.requestRecordingFromShortcut,
      pauseRecording: controller.pauseRecord,
      stopRecording: controller.stopRecord,
      setAudioProfile: controller.setAudioProfile,
      resumeRecording: controller.resumeRecord,
      disconnectDevice: controller.disconnectDevice,
      connectDevice: controller.connectDeviceById,
      connectBoundDevice: controller.connectBoundDevice,
      // A menu scan is an explicit "try now": clear the reconnect ladder first,
      // otherwise a failure keeps waiting out the step reached while the device
      // was away (up to 5 min). The automatic timer callback does not come
      // through here.
      startScan: () {
        controller.resetScanBackoff();
        return controller.startScan();
      },
      stopScan: controller.stopScan,
      bindDevice: controller.bindDevice,
      unbindDevice: controller.unbindDevice,
      openSettings: shellRequests.openSettings,
      shutdown: shutdown,
    ),
  );
}

class SoundcoreManagerApp extends StatefulWidget {
  const SoundcoreManagerApp({
    super.key,
    this.controller,
    this.bridgeHealthRelease,
    this.shellRequests,
  });

  final RecorderController? controller;

  /// Optional owner of the bridge-health listener release handle. When set,
  /// disposing the root widget releases the production listener.
  final BridgeHealthRelease? bridgeHealthRelease;

  /// Optional external shell navigation requests (the menu-bar gear).
  final ShellNavigationRequests? shellRequests;

  @override
  State<SoundcoreManagerApp> createState() => _SoundcoreManagerAppState();
}

class _SoundcoreManagerAppState extends State<SoundcoreManagerApp> {
  @override
  void dispose() {
    widget.bridgeHealthRelease?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = Selector<RecorderController, ThemeMode>(
      selector: (_, controller) => controller.themeMode,
      builder: (context, themeMode, _) => AppLocaleBinding(
        onLocaleApplied: (_) {
          if (defaultTargetPlatform == TargetPlatform.macOS) {
            unawaited(pushMenuBarLocalization());
          }
        },
        builder: (context, locale) => MaterialApp(
          title: 'D3200 Bridge',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          themeMode: themeMode,
          locale: locale,
          supportedLocales: AppL10n.supportedLocales,
          localizationsDelegates: AppL10n.delegates,
          home: AppShell(requests: widget.shellRequests),
        ),
      ),
    );
    final controller = widget.controller;
    if (controller != null) {
      return ChangeNotifierProvider.value(
        value: controller,
        child: _MenuBarThemeSync(child: app),
      );
    }
    return ChangeNotifierProvider(
      create: (_) => RecorderController(),
      child: _MenuBarThemeSync(child: app),
    );
  }
}

/// Pushes the controller's [ThemeMode] to the native menu-bar popover when it
/// changes.
///
/// Sits inside the [ChangeNotifierProvider] so it reads the controller without
/// waiting for a rendered frame: the app can start with its window hidden. It
/// pushes from [didChangeDependencies] and the controller listener, never
/// from [build].
class _MenuBarThemeSync extends StatefulWidget {
  const _MenuBarThemeSync({required this.child});

  final Widget child;

  @override
  State<_MenuBarThemeSync> createState() => _MenuBarThemeSyncState();
}

class _MenuBarThemeSyncState extends State<_MenuBarThemeSync> {
  RecorderController? _controller;
  String? _pushedMode;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncController();
  }

  @override
  void didUpdateWidget(covariant _MenuBarThemeSync oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncController();
  }

  void _syncController() {
    final controller = context.read<RecorderController>();
    if (!identical(controller, _controller)) {
      _controller?.removeListener(_onControllerChanged);
      _controller = controller;
      controller.addListener(_onControllerChanged);
    }
    _pushIfChanged();
  }

  void _onControllerChanged() => _pushIfChanged();

  void _pushIfChanged() {
    final controller = _controller;
    if (controller == null) return;
    final mode = menuBarThemeModeName(controller.themeMode);
    if (mode == _pushedMode) return;
    _pushedMode = mode;
    unawaited(pushMenuBarThemeMode(mode));
  }

  @override
  void dispose() {
    _controller?.removeListener(_onControllerChanged);
    _controller = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Forwards the current take's 10 Hz input level to the native menu-bar
/// popover.
///
/// The meter is observed only while the controller is recording and not
/// paused: adding the observer is what makes the controller compute the
/// level, so idle and paused states cost nothing. Each 100 ms window pushes
/// `updateLiveLevel` (including repeated silence readings so the native 24-bar
/// ring advances and decays cleanly); a no-samples level is pushed as the
/// meter floor, and channel errors are logged and swallowed.
class MenuBarLiveLevelForwarder {
  MenuBarLiveLevelForwarder(this.controller) {
    controller.addListener(_onControllerChanged);
    _syncObserver();
  }

  static const String method = 'updateLiveLevel';

  final RecorderController controller;

  ValueListenable<LiveLevel>? _source;
  bool _disposed = false;

  bool get _live => controller.recording && !controller.recordingPaused;

  void _onControllerChanged() {
    if (_disposed) return;
    _syncObserver();
  }

  void _syncObserver() {
    final next = _live ? controller.liveInputLevel : null;
    if (identical(next, _source)) return;
    _source?.removeListener(_onLevelChanged);
    _source = next;
    next?.addListener(_onLevelChanged);
  }

  void _onLevelChanged() {
    if (_disposed) return;
    final source = _source;
    if (source == null) return;
    final level = source.value;
    final rmsDb = level.hasSamples ? level.rmsDb : LiveLevel.floorDb;
    unawaited(_push(rmsDb));
  }

  Future<void> _push(double rmsDb) async {
    try {
      await const MethodChannel(
        'soundcore/menubar',
      ).invokeMethod<void>(method, rmsDb);
    } catch (error) {
      debugPrint('[MenuBar] live level push failed: $error');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    controller.removeListener(_onControllerChanged);
    _source?.removeListener(_onLevelChanged);
    _source = null;
  }
}
