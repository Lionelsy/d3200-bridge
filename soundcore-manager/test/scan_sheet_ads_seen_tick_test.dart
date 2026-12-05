// C7 follow-up: the connect-guide panel shows `RecorderController.adsSeen`
// ("已见 N 条 BLE 广播"), but the controller only notifies when the *parsed*
// scan list changes (C7 dedup). With no D3200 in range the list stays empty,
// so every batch is "identical" and a constructor snapshot of `adsSeen` would
// freeze at the sheet-open value. The panel therefore samples the live counter
// locally once per second.
//
// These tests pin, without wall-clock sleeps (all time is `tester.pump`):
//   1. a growing counter reaches the text within one second, with no
//      controller notification at all;
//   2. a tick never wakes `context.watch` consumers / the sheet itself;
//   3. the tick is inert while the panel is not scanning;
//   4. the timer is cancelled when the guide panel is disposed (device list
//      replaces it, or the whole sheet goes away).
//
// The private `_ConnectGuidePanel` cannot be imported; it is addressed through
// `find.byWidgetPredicate` so the assertions stay on the public widget tree.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('adsSeen growth reaches the guide panel within 1 s, no notify', (
    tester,
  ) async {
    final ble = _FakeBleService()..adsSeen = 3;
    final c = _SheetTestController(ble: ble)..phase = AppPhase.scanning;
    addTearDown(c.dispose);

    await _mountSheet(tester, c);
    // Drain the controller's own async startup state events (audio player
    // stream states) so the notification counter below sees panel effects only.
    await _settleStartup(tester);

    expect(find.text('已见 3 条 BLE 广播'), findsOneWidget);
    final notifiesAtStart = c.notifies;
    final panelBefore = _guidePanel(tester);

    // A raw advertisement only bumps the BLE counter: no `scanResults` event,
    // no controller notification (the parsed list is still empty).
    ble.adsSeen = 9;
    await tester.pump();

    expect(
      find.text('已见 3 条 BLE 广播'),
      findsOneWidget,
      reason: 'a getter read alone cannot refresh the panel',
    );
    expect(c.notifies, notifiesAtStart);

    await tester.pump(const Duration(seconds: 1));

    expect(
      find.text('已见 9 条 BLE 广播'),
      findsOneWidget,
      reason: 'the local 1 Hz sample must pick up the growth within one second',
    );
    expect(
      c.notifies,
      notifiesAtStart,
      reason: 'the panel reads adsSeen directly; no controller notify is needed',
    );
    expect(
      identical(_guidePanel(tester), panelBefore),
      isTrue,
      reason: 'only the small panel rebuilt, not the sheet that watch()es',
    );
  });

  testWidgets('ticks with an unchanged adsSeen wake no listener or outer build', (
    tester,
  ) async {
    final ble = _FakeBleService()..adsSeen = 4;
    final c = _SheetTestController(ble: ble)..phase = AppPhase.scanning;
    addTearDown(c.dispose);

    var probeBuilds = 0;
    await _mountSheet(tester, c, onProbeBuild: () => probeBuilds++);
    await _settleStartup(tester);

    final notifiesAtStart = c.notifies;
    final probeAtStart = probeBuilds;
    final panelAtStart = _guidePanel(tester);

    // Three 1 Hz samples with nothing changing. The panel's own setState still
    // re-creates its Text each tick (that is the sampling design), but nothing
    // above it may rebuild: no controller notify, no watch() consumer, no
    // sheet rebuild. This is the observable part of "no pointless rebuild".
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();

    expect(c.notifies, notifiesAtStart, reason: 'adsSeen is not a notify source');
    expect(probeBuilds, probeAtStart, reason: 'a context.watch consumer must not rebuild');
    expect(
      identical(_guidePanel(tester), panelAtStart),
      isTrue,
      reason: 'the sheet itself must not rebuild for a local diagnostic tick',
    );
    expect(find.text('已见 4 条 BLE 广播'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the tick stays inert once the panel is not scanning', (
    tester,
  ) async {
    final ble = _FakeBleService()..adsSeen = 2;
    final c = _SheetTestController(ble: ble)..phase = AppPhase.scanning;
    addTearDown(c.dispose);

    await _mountSheet(tester, c);
    await _settleStartup(tester);
    expect(find.text('已见 2 条 BLE 广播'), findsOneWidget);

    // The scan ended without a hit: the same guide panel stays, showing the
    // manual rescan button instead of the waiting row.
    c.phase = AppPhase.idle;
    c.notifyListeners();
    await tester.pump();
    expect(find.text('重新扫描'), findsOneWidget);

    final textBefore = _adsText(tester);
    final panelBefore = _guidePanel(tester);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();

    expect(
      identical(_adsText(tester), textBefore),
      isTrue,
      reason: 'a non-scanning panel must not rebuild on the 1 Hz tick',
    );
    expect(identical(_guidePanel(tester), panelBefore), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('replacing the guide with the device list cancels the timer', (
    tester,
  ) async {
    final ble = _FakeBleService()..adsSeen = 1;
    final c = _SheetTestController(ble: ble)..phase = AppPhase.scanning;
    addTearDown(c.dispose);

    final periodicTimers = <Timer>[];
    // The timer is created in `initState`, i.e. inside `pumpWidget`, so a zone
    // around the mount observes its real handle. Cancellation is otherwise
    // invisible: the callback is guarded by `mounted` and silently no-ops.
    await runZoned(() async {
      await _mountSheet(tester, c);
      await tester.pump(const Duration(milliseconds: 1500));
    }, zoneSpecification: _capturePeriodic(periodicTimers));

    expect(
      periodicTimers,
      hasLength(1),
      reason: 'the guide panel owns exactly one periodic timer',
    );
    final tick = periodicTimers.single;
    expect(tick.isActive, isTrue);

    // A device advert arrives: the sheet swaps to the list panel, disposing
    // the guide panel and its timer. Not bound-advertised, so the sheet's
    // auto-reconnect path stays out of this test.
    c.devices = [
      ScannedDevice(
        id: 'D3200-swap',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      ),
    ];
    c.notifyListeners();
    await tester.pump();

    expect(find.textContaining('已见'), findsNothing);
    expect(
      tick.isActive,
      isFalse,
      reason: 'dispose must cancel the 1 Hz sampling timer',
    );

    // Nothing ticks in the background afterwards.
    await tester.pump(const Duration(seconds: 5));
    expect(tick.isActive, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unmounting the sheet cancels the timer', (tester) async {
    final ble = _FakeBleService()..adsSeen = 1;
    final c = _SheetTestController(ble: ble)..phase = AppPhase.scanning;
    addTearDown(c.dispose);

    final periodicTimers = <Timer>[];
    await runZoned(() async {
      await _mountSheet(tester, c);
      await tester.pump(const Duration(milliseconds: 1200));
    }, zoneSpecification: _capturePeriodic(periodicTimers));

    expect(periodicTimers, hasLength(1));
    final tick = periodicTimers.single;
    expect(tick.isActive, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(
      tick.isActive,
      isFalse,
      reason: 'a dismissed guide panel must not leave a timer behind',
    );

    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  });
}

/// Captures periodic timers created inside the zone, so a test can assert on
/// the real `Timer` handle a private `State` owns.
ZoneSpecification _capturePeriodic(List<Timer> sink) {
  return ZoneSpecification(
    createPeriodicTimer: (self, parent, zone, period, callback) {
      final timer = parent.createPeriodicTimer(zone, period, callback);
      if (period == const Duration(seconds: 1)) sink.add(timer);
      return timer;
    },
  );
}

Future<void> _mountSheet(
  WidgetTester tester,
  RecorderController controller, {
  VoidCallback? onProbeBuild,
}) async {
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              if (onProbeBuild != null) _WatchProbe(onBuild: onProbeBuild),
              const Expanded(child: ScanDevicesSheet()),
            ],
          ),
        ),
      ),
    ),
  );
  // First frame is drawn by `pumpWidget`; this pump runs the sheet's own
  // post-frame reset. It advances no fake time, so the 1 Hz phase is known.
  await tester.pump();
}

/// Drains controller startup notifications without crossing the first 1 s tick
/// boundary in a way that matters: the tests below only require that the next
/// tick is at most 1 s away.
Future<void> _settleStartup(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
}

/// The private guide panel widget instance. `_ScanDevicesSheetState.build`
/// creates a new instance on every sheet rebuild, so identity is a faithful
/// "did something above the panel rebuild?" probe.
Widget _guidePanel(WidgetTester tester) => tester.widget<Widget>(
  find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_ConnectGuidePanel',
  ),
);

/// The "已见 N 条 BLE 广播" line; a new `Text` instance means the panel state
/// rebuilt (the string itself can stay the same).
Widget _adsText(WidgetTester tester) => tester.widget<Widget>(
  find.textContaining('已见'),
);

/// A plain `context.watch` consumer standing in for the rest of the app
/// (shell, screens, menu-bar presenter): it must never rebuild for a local
/// diagnostic tick.
class _WatchProbe extends StatelessWidget {
  const _WatchProbe({required this.onBuild});

  final VoidCallback onBuild;

  @override
  Widget build(BuildContext context) {
    context.watch<RecorderController>();
    onBuild();
    return const SizedBox.shrink();
  }
}

class _SheetTestController extends RecorderController {
  _SheetTestController({required BleService ble})
    : super(ble: ble, loadPersistedState: false) {
    addListener(() => notifies++);
  }

  int notifies = 0;
  int scanStarts = 0;

  @override
  Future<void> startScan() async {
    // The sheet must not reach the real scan path in these tests.
    scanStarts++;
  }
}

class _FakeBleService extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final _connectionState = StreamController<bool>.broadcast();
  final _logs = StreamController<String>.broadcast();

  int _adsSeen = 0;

  /// Mutable on purpose: bumping it models a raw advertisement that the
  /// controller never turns into a `scanResults` event (the parsed list is
  /// empty, so C7 dedup suppresses the notify).
  @override
  int get adsSeen => _adsSeen;

  @override
  set adsSeen(int value) => _adsSeen = value;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<bool> get connectionState => _connectionState.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  bool get isConnected => false;

  @override
  bool get isConnecting => false;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {}

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _scanResults.close();
    await _connectionState.close();
    await _logs.close();
  }
}
