// Storage card labels during the post-delete refresh: the updating copy
// replaces the stale capacity figure in the regular and compact variants,
// then the fresh figure paints once device_info answers.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/fake_ble_service_base.dart';

const _totalKb = 8388608;
const _staleFreeKb = 8388608 - 1258291; // 1.2 GB used
const _freshFreeKb = 8388608 - 4194304; // 4.0 GB used

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    required Size size,
    required Locale locale,
    required Brightness brightness,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
          locale: locale,
          supportedLocales: AppL10n.supportedLocales,
          localizationsDelegates: AppL10n.delegates,
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  RecorderController controllerFor(_StorageBle ble) {
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      audioProfileSink: (_) async {},
      deviceStorageRefreshTimeout: const Duration(seconds: 10),
    );
    c
      ..autoRealtime = false
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..connected = true
      ..info = DeviceInfoModel(
        totalMemoryKb: _totalKb,
        freeMemoryKb: _staleFreeKb,
      );
    addTearDown(c.dispose);
    return c;
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  testWidgets(
    'regular storage line shows the updating label then the fresh figure',
    (tester) async {
      const variants =
          <
            ({
              Locale locale,
              Brightness brightness,
              String stale,
              String updating,
              String fresh,
            })
          >[
            (
              locale: Locale('zh'),
              brightness: Brightness.light,
              stale: '设备存储 1.2 GB / 8.0 GB',
              updating: '设备存储 更新中…',
              fresh: '设备存储 4.0 GB / 8.0 GB',
            ),
            (
              locale: Locale('en'),
              brightness: Brightness.dark,
              stale: 'Device storage 1.2 GB / 8.0 GB',
              updating: 'Device storage updating…',
              fresh: 'Device storage 4.0 GB / 8.0 GB',
            ),
          ];
      final previousLocale = AppL10n.locale;
      addTearDown(() => AppL10n.apply(previousLocale));
      for (final variant in variants) {
        AppL10n.apply(variant.locale);
        final ble = _StorageBle();
        final c = controllerFor(ble);
        await pumpFiles(
          tester,
          c,
          size: const Size(390, 844),
          locale: variant.locale,
          brightness: variant.brightness,
        );

        expect(find.text(variant.stale), findsOneWidget);
        expect(find.text(variant.updating), findsNothing);
        expect(c.storageSummary.deviceRefreshing, isFalse);

        final pending = c.refreshDeviceStorageAfterDelete();
        await tester.pump();

        // Armed and notified synchronously: the regular storage line paints the
        // updating copy instead of the stale capacity figure.
        expect(c.storageSummary.deviceRefreshing, isTrue);
        expect(find.text(variant.updating), findsOneWidget);
        expect(find.text(variant.stale), findsNothing);
        expect(await pending, isTrue);
        expect(ble.getDeviceInfoRequests, 1);
        expect(c.statusMessage, isNull);

        ble.emitDeviceInfo(totalMemoryKb: _totalKb, freeMemoryKb: _freshFreeKb);
        await tester.pump();
        await tester.pump();

        // The accepted device_info clears the flag and paints the fresh figure.
        expect(c.storageSummary.deviceRefreshing, isFalse);
        expect(find.text(variant.fresh), findsOneWidget);
        expect(find.text(variant.updating), findsNothing);
        expect(find.text(variant.stale), findsNothing);
        expect(tester.takeException(), isNull);
        await unmount(tester);
      }
    },
  );

  testWidgets(
    'compact storage line shows the updating label instead of the stale figure',
    (tester) async {
      const variants =
          <
            ({
              Locale locale,
              Brightness brightness,
              String stale,
              String updating,
              String fresh,
            })
          >[
            (
              locale: Locale('zh'),
              brightness: Brightness.light,
              stale: '设备存储 1.2 GB / 8.0 GB · 本地 0 个 · 0 B',
              updating: '设备存储 更新中… · 本地 0 个 · 0 B',
              fresh: '设备存储 4.0 GB / 8.0 GB · 本地 0 个 · 0 B',
            ),
            (
              locale: Locale('en'),
              brightness: Brightness.dark,
              stale:
                  'Device storage 1.2 GB / 8.0 GB · Local 0 recordings · 0 B',
              updating: 'Device storage updating… · Local 0 recordings · 0 B',
              fresh:
                  'Device storage 4.0 GB / 8.0 GB · Local 0 recordings · 0 B',
            ),
          ];
      final previousLocale = AppL10n.locale;
      addTearDown(() => AppL10n.apply(previousLocale));
      for (final variant in variants) {
        AppL10n.apply(variant.locale);
        final ble = _StorageBle();
        final c = controllerFor(ble);
        // 720x560 takes the compact one-line storage strip.
        await pumpFiles(
          tester,
          c,
          size: const Size(720, 560),
          locale: variant.locale,
          brightness: variant.brightness,
        );

        expect(find.text(variant.stale), findsOneWidget);
        expect(find.text(variant.updating), findsNothing);
        expect(find.textContaining('1.2 GB / 8.0 GB'), findsOneWidget);

        final pending = c.refreshDeviceStorageAfterDelete();
        await tester.pump();

        expect(c.storageSummary.deviceRefreshing, isTrue);
        expect(find.text(variant.updating), findsOneWidget);
        expect(find.text(variant.stale), findsNothing);
        expect(
          find.textContaining('1.2 GB / 8.0 GB'),
          findsNothing,
          reason: 'the compact line must not keep the stale figure',
        );
        expect(
          find.textContaining('更新中…'),
          variant.locale.languageCode == 'zh' ? findsOneWidget : findsNothing,
        );
        expect(
          find.textContaining('updating…'),
          variant.locale.languageCode == 'en' ? findsOneWidget : findsNothing,
        );
        expect(await pending, isTrue);
        expect(ble.getDeviceInfoRequests, 1);

        ble.emitDeviceInfo(totalMemoryKb: _totalKb, freeMemoryKb: _freshFreeKb);
        await tester.pump();
        await tester.pump();

        expect(c.storageSummary.deviceRefreshing, isFalse);
        expect(find.text(variant.fresh), findsOneWidget);
        expect(find.text(variant.updating), findsNothing);
        expect(find.textContaining('1.2 GB / 8.0 GB'), findsNothing);
        expect(tester.takeException(), isNull);
        await unmount(tester);
      }
    },
  );
}

// ── silent device_info fake ──────────────────────────────────────────────

class _StorageBle extends FakeBleServiceBase {
  _StorageBle() : super(connectedFlag: true);

  final List<List<int>> writes = [];
  int getDeviceInfoRequests = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    writes.add(List<int>.of(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      getDeviceInfoRequests++;
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  void emitDeviceInfo({required int totalMemoryKb, required int freeMemoryKb}) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // mic battery raw
    raw[11] = 1; // charging
    final data = raw.buffer.asByteData();
    data.setUint32(33, totalMemoryKb, Endian.little);
    data.setUint32(37, freeMemoryKb, Endian.little);
    raw[47] = 8; // box battery raw
    raw[59] = 0; // recording
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }
}

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
