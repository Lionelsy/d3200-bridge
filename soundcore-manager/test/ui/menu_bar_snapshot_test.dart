// Contract tests for the menu-bar snapshot (spec §Dart 契约 :41-118).
//
// The truth table is generated from all boolean combinations and compared with
// the literal spec expressions, so a changed derived rule cannot stay green.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _topLevelKeys = <String>[
  'connected',
  'bound',
  'scanning',
  'busy',
  'recording',
  'paused',
  'deviceName',
  'micBattery',
  'boxBattery',
  'micCharging',
  'boxCharging',
  'audioProfile',
  'stateLabel',
  'status',
  'error',
  'devices',
  'canStart',
  'canPause',
  'canResume',
  'canStop',
  'canDisconnect',
  'canBind',
  'canUnbind',
  'canScan',
  'canStopScan',
];

MenuBarSnapshot _snapshot({
  bool connected = false,
  bool bound = false,
  bool scanning = false,
  bool busy = false,
  bool recording = false,
  bool paused = false,
  String? deviceName,
  int? micBattery,
  int? boxBattery,
  bool micCharging = false,
  bool boxCharging = false,
  List<MenuBarDevice> devices = const [],
  String stateLabel = '未连接',
  String? status,
  String? error,
  bool takeStateUnknown = false,
  bool startQueued = false,
  bool takeReadOnly = false,
  bool deviceButtonTake = false,
}) => MenuBarSnapshot(
  connected: connected,
  bound: bound,
  scanning: scanning,
  busy: busy,
  recording: recording,
  paused: paused,
  deviceName: deviceName,
  micBattery: micBattery,
  boxBattery: boxBattery,
  micCharging: micCharging,
  boxCharging: boxCharging,
  audioProfile: 'shirt',
  stateLabel: stateLabel,
  status: status,
  error: error,
  devices: devices,
  takeStateUnknown: takeStateUnknown,
  startQueued: startQueued,
  takeReadOnly: takeReadOnly,
  deviceButtonTake: deviceButtonTake,
);

ScannedDevice _device(
  String id, {
  String? name,
  int rssi = -50,
  String? productCode,
  bool isD3200 = false,
  bool bound = false,
}) => ScannedDevice(
  id: id,
  name: name ?? id,
  rssi: rssi,
  productCode: productCode,
  isD3200: isD3200,
  isBoundAdvertised: bound,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    AppSettingsStore.debugFileOverride = null;
  });

  test('derived capabilities match the spec truth table', () {
    for (final connected in const [false, true]) {
      for (final bound in const [false, true]) {
        for (final scanning in const [false, true]) {
          for (final busy in const [false, true]) {
            for (final recording in const [false, true]) {
              for (final paused in const [false, true]) {
                for (final takeStateUnknown in const [false, true]) {
                  for (final takeReadOnly
                      in (recording || paused)
                          ? const [false, true]
                          : const [false]) {
                    for (final deviceButtonTake in const [false, true]) {
                      final s = _snapshot(
                        connected: connected,
                        bound: bound,
                        scanning: scanning,
                        busy: busy,
                        recording: recording,
                        paused: paused,
                        takeStateUnknown: takeStateUnknown,
                        takeReadOnly: takeReadOnly,
                        deviceButtonTake: deviceButtonTake,
                      );
                      final label =
                          'connected=$connected bound=$bound '
                          'scanning=$scanning busy=$busy recording=$recording '
                          'paused=$paused takeStateUnknown=$takeStateUnknown '
                          'takeReadOnly=$takeReadOnly '
                          'deviceButtonTake=$deviceButtonTake';
                      // A connected device with an unresolved take may start
                      // (the controller probes first); an offline bound one may
                      // not. `busy` already covers a finalizing take.
                      expect(
                        s.canStart,
                        !recording &&
                            !paused &&
                            !busy &&
                            !scanning &&
                            (connected || (bound && !takeStateUnknown)),
                        reason: 'canStart $label',
                      );
                      expect(
                        s.canPause,
                        connected && recording && !busy && !takeReadOnly,
                        reason: 'canPause $label',
                      );
                      expect(
                        s.canResume,
                        connected && paused && !busy && !takeReadOnly,
                        reason: 'canResume $label',
                      );
                      // A queued start is the one extra stop reason, so it is
                      // asserted over both values inside the existing loops
                      // instead of adding a dimension every other capability
                      // would have to repeat.
                      for (final startQueued in const [false, true]) {
                        final stop = startQueued
                            ? _snapshot(
                                connected: connected,
                                bound: bound,
                                scanning: scanning,
                                busy: busy,
                                recording: recording,
                                paused: paused,
                                takeStateUnknown: takeStateUnknown,
                                startQueued: true,
                                takeReadOnly: takeReadOnly,
                                deviceButtonTake: deviceButtonTake,
                              )
                            : s;
                        expect(
                          stop.canStop,
                          connected &&
                              (recording ||
                                  paused ||
                                  takeStateUnknown ||
                                  startQueued) &&
                              !busy &&
                              !(takeReadOnly && (recording || paused)),
                          reason: 'canStop $label startQueued=$startQueued',
                        );
                      }
                      expect(
                        s.canDisconnect,
                        connected &&
                            !recording &&
                            !paused &&
                            !takeStateUnknown &&
                            !busy,
                        reason: 'canDisconnect $label',
                      );
                      expect(
                        s.canBind,
                        connected &&
                            !bound &&
                            !recording &&
                            !paused &&
                            !takeStateUnknown &&
                            !busy,
                        reason: 'canBind $label',
                      );
                      expect(
                        s.canUnbind,
                        connected &&
                            bound &&
                            !recording &&
                            !paused &&
                            !takeStateUnknown &&
                            !busy,
                        reason: 'canUnbind $label',
                      );
                      // Paused no longer blocks scanning — the offline paused
                      // bar offers 「连接设备」 as its only actionable entry.
                      expect(
                        s.canScan,
                        !connected && !recording && !busy && !scanning,
                        reason: 'canScan $label',
                      );
                      expect(
                        s.canStopScan,
                        scanning,
                        reason: 'canStopScan $label',
                      );
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    // Cancelling a queued start stays possible while a read-only take is open.
    final queued = _snapshot(
      connected: true,
      startQueued: true,
      takeReadOnly: true,
    );
    expect(
      queued.canStop,
      isTrue,
      reason: 'canStop connected=true startQueued=true takeReadOnly=true',
    );
  });

  test(
    'an unknown take can be stopped; a start is probed only while online',
    () {
      final offline = _snapshot(bound: true, takeStateUnknown: true);
      expect(
        offline.canStart,
        isFalse,
        reason: 'an offline device cannot prove its take state before a start',
      );
      expect(
        offline.canStop,
        isFalse,
        reason: 'stop needs a live link even when the take is unknown',
      );
      expect(offline.canScan, isTrue, reason: 'scan is the recovery entry');
      expect(offline.canDisconnect, isFalse);
      expect(offline.canBind, isFalse);

      final live = _snapshot(connected: true, takeStateUnknown: true);
      expect(
        live.canStart,
        isTrue,
        reason: 'a live link lets the controller probe before starting',
      );
      expect(live.canStop, isTrue);
      expect(live.canDisconnect, isFalse);
      expect(live.canBind, isFalse);
      expect(live.canScan, isFalse, reason: 'scan stays gated on connected');

      // Finalizing is a capability-level busy: same rule for every entry.
      final finalizing = _snapshot(connected: true, busy: true);
      expect(finalizing.canStart, isFalse);
      expect(finalizing.busy, isTrue);
    },
  );

  test('bound-but-offline may start, pause/resume/stop need a live link', () {
    final offlineBound = _snapshot(bound: true);
    expect(offlineBound.canStart, isTrue);
    expect(offlineBound.canPause, isFalse);
    expect(offlineBound.canResume, isFalse);
    expect(offlineBound.canStop, isFalse);
    expect(offlineBound.canScan, isTrue);
    expect(offlineBound.canDisconnect, isFalse);
    expect(offlineBound.canBind, isFalse);
    expect(offlineBound.canUnbind, isFalse);

    final pausedOffline = _snapshot(bound: true, paused: true);
    expect(pausedOffline.canStart, isFalse);
    expect(pausedOffline.canResume, isFalse);
    expect(
      pausedOffline.canScan,
      isTrue,
      reason: 'the offline paused bar offers 连接设备, so scan is allowed',
    );
    expect(pausedOffline.canStop, isFalse);
  });

  test('toJson has exactly the frozen 25 keys in order', () {
    final json = _snapshot().toJson();
    expect(json.keys.toList(), _topLevelKeys);
    expect(json.keys.toSet(), hasLength(25));
  });

  test('busy and queued payloads keep the frozen 25 keys', () {
    // Wording changes only: the busy header reuses the existing
    // `stateLabel`/`status` slots instead of adding a new operation field.
    final busy = _snapshot(
      connected: true,
      busy: true,
      stateLabel: '正在保存…',
    ).toJson();
    expect(busy.keys.toList(), _topLevelKeys);
    expect(busy.keys, hasLength(25));
    expect(busy.containsKey('status'), isTrue);
    expect(busy['status'], isNull);
    expect(busy['busy'], isTrue);
    expect(busy['stateLabel'], '正在保存…');

    final queued = _snapshot(
      connected: true,
      stateLabel: '正在保存上一段…',
      status: '正在保存上一段，将自动开始',
      startQueued: true,
    ).toJson();
    expect(queued.keys.toList(), _topLevelKeys);
    expect(queued.keys, hasLength(25));
    expect(queued['status'], '正在保存上一段，将自动开始');
    expect(queued.containsKey('startQueued'), isFalse);
  });

  test('takeStateUnknown is internal and never becomes a 26th key', () {
    final json = _snapshot(connected: true, takeStateUnknown: true).toJson();
    expect(json.keys.toList(), _topLevelKeys);
    expect(json.containsKey('takeStateUnknown'), isFalse);
    expect(json.keys, hasLength(25));
  });

  test('the disclosure state adds no menu-bar key', () {
    // The notice is a Home disclosure, not a menu-bar action. Even a
    // controller that reports it pending must keep the frozen 25-key payload.
    final c = _NoticeSnapshotController();
    addTearDown(c.dispose);
    final json = MenuBarSnapshot.fromController(c).toJson();
    expect(json.keys.toList(), _topLevelKeys);
    expect(json.keys, hasLength(25));
    expect(json.containsKey('autoDeleteNoticeSeen'), isFalse);

    final source = File('lib/state/menu_bar_snapshot.dart').readAsStringSync();
    expect(
      source,
      isNot(contains('autoDeleteNotice')),
      reason: 'the disclosure state must not add a menu-bar snapshot field or key',
    );
  });

  test('toJson values are JSON-native and encodable', () {
    final json = _snapshot(
      connected: true,
      bound: true,
      deviceName: 'Bean',
      micBattery: 85,
      boxBattery: 90,
      micCharging: true,
      boxCharging: true,
      status: 'status',
      error: 'error',
      devices: const [
        MenuBarDevice(
          id: 'id-1',
          name: 'Bean',
          rssi: -42,
          boundAdvertised: true,
        ),
      ],
    ).toJson();

    expect(json['connected'], isA<bool>());
    expect(json['bound'], isA<bool>());
    expect(json['scanning'], isA<bool>());
    expect(json['busy'], isA<bool>());
    expect(json['recording'], isA<bool>());
    expect(json['paused'], isA<bool>());
    expect(json['deviceName'], isA<String>());
    expect(json['micBattery'], isA<int>());
    expect(json['boxBattery'], isA<int>());
    expect(json['micCharging'], isA<bool>());
    expect(json['boxCharging'], isA<bool>());
    expect(json['audioProfile'], isA<String>());
    expect(json['stateLabel'], isA<String>());
    expect(json['status'], isA<String>());
    expect(json['error'], isA<String>());
    expect(json['devices'], isA<List<Map<String, Object?>>>());
    for (final key in const [
      'canStart',
      'canPause',
      'canResume',
      'canStop',
      'canDisconnect',
      'canBind',
      'canUnbind',
      'canScan',
      'canStopScan',
    ]) {
      expect(json[key], isA<bool>(), reason: key);
    }

    final device = (json['devices']! as List<Map<String, Object?>>).single;
    expect(device.keys.toList(), const [
      'id',
      'name',
      'rssi',
      'boundAdvertised',
    ]);
    expect(device['id'], 'id-1');
    expect(device['name'], 'Bean');
    expect(device['rssi'], -42);
    expect(device['boundAdvertised'], isTrue);

    final encoded = jsonEncode(json);
    final decoded = jsonDecode(encoded) as Map<String, Object?>;
    expect(decoded.keys.toSet(), json.keys.toSet());
  });

  test('nullable fields stay null and jsonEncode succeeds', () {
    final json = _snapshot(devices: const []).toJson();
    expect(json['deviceName'], isNull);
    expect(json['micBattery'], isNull);
    expect(json['boxBattery'], isNull);
    expect(json['status'], isNull);
    expect(json['error'], isNull);
    expect(json['devices'], isEmpty);
    expect(jsonEncode(json), isNotNull);
  });

  group('candidates', () {
    test('non-Soundcore advertisements are filtered out', () {
      final c = _controller();
      c.devices = [_device('a', name: 'AirPods Pro')];
      expect(MenuBarSnapshot.fromController(c).devices, isEmpty);
    });

    test('productCode D3200 is kept even with an unknown name', () {
      final c = _controller();
      c.devices = [_device('a', name: 'Mystery', productCode: 'D3200')];
      final devices = MenuBarSnapshot.fromController(c).devices;
      expect(devices.map((d) => d.id), ['a']);
    });

    test('D3200 sorts before non-D3200 regardless of RSSI', () {
      final c = _controller();
      c.devices = [
        _device('other', name: 'soundcore Work', rssi: -10),
        _device('d3', name: 'D3200', rssi: -90, isD3200: true),
      ];
      expect(MenuBarSnapshot.fromController(c).devices.map((d) => d.id), [
        'd3',
        'other',
      ]);
    });

    test('within a group RSSI descending', () {
      final c = _controller();
      c.devices = [
        _device('a', name: 'D3200 A', rssi: -80, isD3200: true),
        _device('b', name: 'D3200 B', rssi: -30, isD3200: true),
        _device('c', name: 'D3200 C', rssi: -55, isD3200: true),
      ];
      expect(MenuBarSnapshot.fromController(c).devices.map((d) => d.id), [
        'b',
        'c',
        'a',
      ]);
    });

    test('duplicate ids collapse and the D3200 entry wins', () {
      final c = _controller();
      c.devices = [
        _device('same', name: 'soundcore Work', rssi: -5),
        _device('same', name: 'D3200', rssi: -80, isD3200: true),
      ];
      final devices = MenuBarSnapshot.fromController(c).devices;
      expect(devices, hasLength(1));
      expect(devices.single.id, 'same');
      expect(devices.single.name, 'D3200');
    });

    test('ten candidates truncate to eight and keep every D3200', () {
      final c = _controller();
      c.devices = [
        for (var i = 0; i < 6; i++)
          _device('d3-$i', name: 'D3200 $i', rssi: -70 + i, isD3200: true),
        for (var i = 0; i < 4; i++)
          _device('other-$i', name: 'soundcore Work $i', rssi: -10 + i),
      ];
      final devices = MenuBarSnapshot.fromController(c).devices;
      expect(devices, hasLength(8));
      expect(devices.take(6).every((d) => d.id.startsWith('d3-')), isTrue);
    });

    test('empty scan list yields an empty candidate list', () {
      final c = _controller();
      c.devices = [];
      expect(MenuBarSnapshot.fromController(c).devices, isEmpty);
    });

    test('candidate fields come from the scanned device', () {
      final c = _controller()
        ..bound = true
        ..lastKnownDevice = _device('x', name: 'D3200');
      c.devices = [
        _device('x', name: 'D3200', rssi: -33, isD3200: true, bound: true),
      ];
      final device = MenuBarSnapshot.fromController(c).devices.single;
      expect(device.id, 'x');
      expect(device.name, 'D3200');
      expect(device.rssi, -33);
      expect(
        device.boundAdvertised,
        isTrue,
        reason: 'a real advertisement for the persisted bound device is marked',
      );
    });

    test('a bound advertisement for another device is not marked', () {
      final c = _controller()
        ..connected = false
        ..bound = true
        ..lastKnownDevice = _device('known-1', name: 'soundcore Work')
        ..devices = [_device('other', name: 'soundcore Work', bound: true)];

      final device = MenuBarSnapshot.fromController(c).devices.single;
      expect(device.id, 'other');
      expect(device.boundAdvertised, isFalse);
    });

    test('bound-but-offline yields no synthetic row but keeps the name', () {
      final c = _controller()
        ..connected = false
        ..bound = true
        ..lastKnownDevice = _device(
          'known-1',
          name: 'soundcore Work',
          rssi: -55,
        )
        ..devices = [];

      // The native `connectBoundDevice` fallback resolves the name
      // itself, so a synthetic candidate would duplicate the same device.
      final devices = MenuBarSnapshot.fromController(c).devices;
      expect(devices, isEmpty);
      expect(MenuBarSnapshot.fromController(c).deviceName, 'soundcore Work');
    });

    test('a connected device does not inject an offline candidate', () {
      final c = _controller()
        ..connected = true
        ..bound = true
        ..lastKnownDevice = _device('known-1', name: 'soundcore Work')
        ..devices = [];

      expect(MenuBarSnapshot.fromController(c).devices, isEmpty);
    });

    test('a real bound advertisement de-dupes by id and keeps the cap', () {
      final c = _controller()
        ..connected = false
        ..bound = true
        ..lastKnownDevice = _device('known-1', name: 'soundcore Work')
        ..devices = [
          for (var i = 0; i < 7; i++)
            _device('d3-$i', name: 'D3200 $i', rssi: -70 + i, isD3200: true),
          // A real advertisement for the persisted device.
          _device('known-1', name: 'soundcore Work', rssi: -90),
        ];

      final devices = MenuBarSnapshot.fromController(c).devices;
      expect(devices, hasLength(8));
      final bound = devices.where((d) => d.id == 'known-1').toList();
      expect(
        bound,
        hasLength(1),
        reason: 'the same scanned id must only appear once',
      );
      expect(
        bound.single.boundAdvertised,
        isTrue,
        reason: 'a scanned entry for the bound device is marked',
      );

      // Eight distinct scanned devices must stay capped at eight.
      final full = _controller()
        ..connected = false
        ..bound = true
        ..lastKnownDevice = _device('known-9', name: 'soundcore Work 9')
        ..devices = [
          for (var i = 0; i < 8; i++)
            _device('d3-$i', name: 'D3200 $i', rssi: -70 + i, isD3200: true),
        ];
      final capped = MenuBarSnapshot.fromController(full).devices;
      expect(capped, hasLength(8));
      expect(
        capped.map((d) => d.id),
        isNot(contains('known-9')),
        reason: 'no synthetic persisted-device row consumes a slot',
      );
    });
  });

  group('fromController wiring', () {
    test('reads device name, status, error and audio profile', () {
      final c = _controller()
        ..connected = true
        ..activeDevice = _device('a', name: 'Bean')
        ..statusMessage = '工作中'
        ..errorMessage = '出错了'
        ..audioProfile = AudioProfile.close;
      final s = MenuBarSnapshot.fromController(c);
      expect(s.deviceName, 'Bean');
      // An idle statusMessage is stale UI text, not menu bar content.
      expect(s.status, isNull);
      expect(s.error, '出错了');
      expect(s.audioProfile, 'close');
      expect(s.stateLabel, '已连接');
    });

    test('the off profile enters the frozen snapshot value', () {
      final c = _controller()..audioProfile = AudioProfile.off;
      final s = MenuBarSnapshot.fromController(c);
      expect(s.audioProfile, 'off');
      // The value changes; the frozen 25-key contract does not.
      expect(s.toJson()['audioProfile'], 'off');
      expect(s.toJson().keys, hasLength(25));
    });

    test('a failed bridge reuses the error row with reason and next step', () {
      final c = _controller()
        ..updateBridgeHealth(
          nextBridgeHealth(
            const BridgeHealth.starting(),
            'device not found: soundcore Work',
          ),
        );
      final s = MenuBarSnapshot.fromController(c);
      expect(
        s.error,
        '桥接异常：未找到虚拟声卡 soundcore Work，请检查驱动；重装驱动后重试',
      );
      expect(s.error, contains(c.bridgeHealth.reason!));
      expect(s.error, contains(c.bridgeHealth.nextStep!));
      expect(
        s.error,
        isNot(contains('device not found')),
        reason: 'the raw helper line stays in the log, not the menu bar',
      );
      // The hint rides on the existing key: the frozen 25-key contract holds.
      expect(s.toJson()['error'], s.error);
      expect(s.toJson().keys, hasLength(25));
    });

    test('failed bridge copy also fits the 44-rune two-line budget', () {
      for (final line in const [
        'device not found: soundcore Work',
        'setDeviceID failed: -10875',
        '[Bridge] could not connect to 127.0.0.1:17890',
      ]) {
        final health = nextBridgeHealth(const BridgeHealth.starting(), line);
        final s = MenuBarSnapshot.fromController(
          _controller()..updateBridgeHealth(health),
        );
        expect(s.error, isNotNull, reason: line);
        expect(
          s.error!.runes.length,
          lessThanOrEqualTo(44),
          reason: '«${s.error}» must fit the 300 pt / two-line budget',
        );
      }
    });

    test('a partial ready bridge explains the missing axis in the error row', () {
      const cases = <(List<String>, String, String)>[
        (
          ['[Bridge] audio profile=shirt', 'pcm2blackhole ready: soundcore Work'],
          '音频通道尚未接通',
          '确认 17890 端口空闲后重试',
        ),
        (
          [
            '[Bridge] audio profile=shirt',
            'pcm2blackhole ready: soundcore Work',
            '[Bridge] connected to 127.0.0.1:17890',
          ],
          '回读检测未就绪',
          '检查麦克风权限后重试',
        ),
        (
          [
            '[Bridge] audio profile=shirt',
            'pcm2blackhole ready: soundcore Work',
            '[Bridge] monitor listening on soundcore Work',
          ],
          '音频通道尚未接通',
          '确认 17890 端口空闲后重试',
        ),
        (
          [
            '[Bridge] audio profile=shirt',
            'pcm2blackhole ready: soundcore Work',
            '[Bridge] connected to 127.0.0.1:17890',
            '[Bridge] monitor start failed: boom',
          ],
          '回读检测未就绪，请检查麦克风权限',
          '检查麦克风权限后重试',
        ),
        (
          [
            '[Bridge] audio profile=shirt',
            'pcm2blackhole ready: soundcore Work',
            '[Bridge] connected to 127.0.0.1:17890',
            '[Bridge] watchdog: output silent at device -> restart',
          ],
          '未检测到虚拟麦克风输出，正在恢复',
          '等待桥接自动恢复，或查看桥接日志',
        ),
        (
          [
            '[Bridge] audio profile=shirt',
            'pcm2blackhole ready: soundcore Work',
            '[Bridge] connected to 127.0.0.1:17890',
            '[Bridge] microphone permission denied; no-hear watchdog disabled',
          ],
          microphonePermissionReason,
          microphonePermissionNextStep,
        ),
      ];

      for (final (lines, reason, nextStep) in cases) {
        var health = const BridgeHealth.starting();
        for (final line in lines) {
          health = nextBridgeHealth(health, line);
        }
        final c = _controller()..updateBridgeHealth(health);
        expect(c.connected, isTrue);
        expect(health.endToEndReady, isFalse);
        final s = MenuBarSnapshot.fromController(c);
        expect(s.error, '桥接未就绪：$reason；$nextStep');
        expect(
          s.error!.runes.length,
          lessThanOrEqualTo(44),
          reason: '«$reason» must fit the 300 pt / two-line budget',
        );
        expect(s.toJson().keys.toList(), _topLevelKeys);
        expect(s.toJson()['error'], s.error);
      }
    });

    test('starting, profile-only and end-to-end ready add no error line', () {
      final c = _controller();
      expect(MenuBarSnapshot.fromController(c).error, isNull);

      // profile= proves nothing: it must not flash a warning either.
      c.updateBridgeHealth(
        nextBridgeHealth(const BridgeHealth.starting(), '[Bridge] audio profile=shirt'),
      );
      expect(MenuBarSnapshot.fromController(c).error, isNull);

      c.updateBridgeHealth(
        const BridgeHealth.ready(
          engineAxis: BridgeAxisState.up,
          tcpAxis: BridgeAxisState.up,
          readbackAxis: BridgeAxisState.up,
        ),
      );
      expect(MenuBarSnapshot.fromController(c).error, isNull);
    });

    test('a partial bridge is not surfaced while the device is offline', () {
      var health = const BridgeHealth.starting();
      for (final line in const [
        '[Bridge] audio profile=shirt',
        'pcm2blackhole ready: soundcore Work',
      ]) {
        health = nextBridgeHealth(health, line);
      }
      final c = _controller()
        ..connected = false
        ..updateBridgeHealth(health);

      expect(MenuBarSnapshot.fromController(c).error, isNull);
    });

    test('a failed bridge still surfaces while the device is offline', () {
      final c = _controller()
        ..connected = false
        ..updateBridgeHealth(
          nextBridgeHealth(
            const BridgeHealth.starting(),
            'engine start failed: boom',
          ),
        );

      expect(MenuBarSnapshot.fromController(c).error, contains('桥接异常：'));
    });

    test('a failed bridge never disables the recording capabilities', () {
      final c = _controller()
        ..updateBridgeHealth(
          nextBridgeHealth(
            const BridgeHealth.starting(),
            'device not found: soundcore Work',
          ),
        );
      final s = MenuBarSnapshot.fromController(c);

      expect(s.error, isNotNull);
      // Bridge health affects what the user hears, not what the device records.
      expect(s.canStart, isTrue);
      expect(s.canPause, isFalse);
      expect(s.canResume, isFalse);
      expect(s.canStop, isFalse);
      expect(s.canDisconnect, isTrue);
      expect(s.toJson().keys, hasLength(25));
    });

    test('a permission-only degraded bridge adds no error row and no new keys', () {
      final c = _controller()
        ..updateBridgeHealth(
          const BridgeHealth.ready(
            detail: microphonePermissionDetail,
            degraded: true,
          ),
        );
      final s = MenuBarSnapshot.fromController(c);

      // The warning lives on the settings/device surface; the menu bar only
      // borrows `error` for a failed or connected-but-partial bridge.
      expect(s.error, isNull);
      expect(s.toJson().keys.toList(), _topLevelKeys);
      expect(s.toJson().keys, hasLength(25));
    });

    test('a mapped BLE failure keeps the frozen 25-key payload', () {
      final c = _controller()
        ..errorMessage = bleErrorText(
          PlatformException(code: 'gatt-133', message: 'write failed'),
        );
      final s = MenuBarSnapshot.fromController(c);

      expect(s.error, bleGenericErrorText);
      expect(s.error, isNot(contains('PlatformException')));
      expect(s.error, isNot(contains('gatt-133')));
      expect(s.toJson().keys.toList(), _topLevelKeys);
      expect(s.toJson()['error'], bleGenericErrorText);
    });

    test('a controller error wins over the bridge hint', () {
      final c = _controller()
        ..errorMessage = '录音失败'
        ..updateBridgeHealth(const BridgeHealth.failed(detail: '音频引擎启动失败'));
      expect(MenuBarSnapshot.fromController(c).error, '录音失败');
    });

    test('deviceName falls back to lastKnownDevice only while offline', () {
      final c = _controller()
        ..connected = false
        ..activeDevice = _device('a', name: 'Active')
        ..lastKnownDevice = _device('b', name: 'LastKnown');
      expect(MenuBarSnapshot.fromController(c).deviceName, 'LastKnown');

      c
        ..connected = true
        ..activeDevice = null;
      // Connected with no active device: the spec says use activeDevice only.
      expect(MenuBarSnapshot.fromController(c).deviceName, isNull);
    });

    test('deviceName is null when nothing is known', () {
      final c = _controller();
      expect(MenuBarSnapshot.fromController(c).deviceName, isNull);
    });

    test('connecting shows the target, never the previous battery', () {
      final c = _controller()
        ..connected = false
        ..phase = AppPhase.connecting
        ..activeDevice = _device('B', name: 'soundcore Work B')
        ..lastKnownDevice = _device('A', name: 'soundcore Work A')
        ..info = DeviceInfoModel(battery: 11, boxBattery: 22)
        ..lastKnownInfo = DeviceInfoModel(battery: 33, boxBattery: 44);

      final s = MenuBarSnapshot.fromController(c);
      expect(
        s.deviceName,
        'soundcore Work B',
        reason: 'the connect target is already activeDevice',
      );
      expect(
        s.micBattery,
        isNull,
        reason: 'unowned A models must not answer for device B',
      );
      expect(s.boxBattery, isNull);
      expect(c.infoForDevice('B'), isNull);
    });

    test('a device switch keeps A model data scoped to A', () {
      final c = _controller()
        ..connected = true
        ..activeDevice = _device('B', name: 'soundcore Work B')
        ..lastKnownDevice = _device('A', name: 'soundcore Work A')
        ..lastKnownInfo = DeviceInfoModel(battery: 55, boxBattery: 66);
      // `lastKnownInfo` was assigned without an owner in this direct test;
      // with a concrete display device it must not be served as B's battery.
      final live = MenuBarSnapshot.fromController(c);
      expect(live.deviceName, 'soundcore Work B');
      expect(live.micBattery, isNull);
      expect(live.boxBattery, isNull);
      expect(c.infoForDevice(null)?.battery, 55);
    });

    test('Wi-Fi export is busy and disables start and disconnect', () {
      final c = _controller()..bound = true;

      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
      final transferring = MenuBarSnapshot.fromController(c);
      expect(transferring.busy, isTrue);
      expect(transferring.canStart, isFalse);
      expect(transferring.canDisconnect, isFalse);
      expect(transferring.canScan, isFalse);

      c.exportProgress = ExportProgress(phase: ExportPhase.awaitJoin);
      expect(c.isExporting, isFalse, reason: 'awaitJoin is not transferring');
      expect(c.isWifiExportSession, isTrue);
      final joining = MenuBarSnapshot.fromController(c);
      expect(joining.busy, isTrue);
      expect(joining.canStart, isFalse);
      expect(joining.canDisconnect, isFalse);

      c.exportProgress = ExportProgress(phase: ExportPhase.done);
      expect(MenuBarSnapshot.fromController(c).busy, isFalse);
    });

    test('a connected busy operation keeps one header line', () {
      final c = _controller();
      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);

      final s = MenuBarSnapshot.fromController(c);
      expect(s.busy, isTrue);
      expect(s.stateLabel, '正在导出…');
      expect(
        s.status,
        isNull,
        reason: 'the state line already carries the operation; no duplicate',
      );
    });

    test('offline export keeps the operation fact in the detail line', () {
      final c = _controller()
        ..connected = false
        ..bound = true;
      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);

      final s = MenuBarSnapshot.fromController(c);
      expect(s.busy, isTrue);
      // Offline the state line must stay 「未连接」, so dropping the detail
      // would hide that an export is running.
      expect(s.stateLabel, '未连接');
      expect(s.status, '正在导出…');
      expect(s.status, isNot(s.stateLabel));
      final json = s.toJson();
      expect(json.keys.toList(), _topLevelKeys);
      expect(json.containsKey('status'), isTrue);
      expect(json['status'], '正在导出…');
    });

    test('the raw fileId status never reaches the menu bar', () {
      final c = _controller()
        ..connected = true
        ..statusMessage = '已连接';
      expect(MenuBarSnapshot.fromController(c).stateLabel, '已连接');
      expect(MenuBarSnapshot.fromController(c).status, isNull);

      c
        ..recording = true
        ..statusMessage = '录音中 · 文件 42';
      final recording = MenuBarSnapshot.fromController(c);
      expect(recording.stateLabel, '录音中');
      expect(recording.status, '录音状态待确认，请在录音豆上按键结束');
      expect(recording.canPause, isFalse);
      expect(recording.canStop, isFalse);
      expect(recording.status, isNot(contains('42')));

      c
        ..recording = false
        ..phase = AppPhase.busy
        ..statusMessage = '已停止录音（12s）';
      final saving = MenuBarSnapshot.fromController(c);
      expect(saving.stateLabel, '正在保存…');
      // The connected busy header carries the operation once. The state
      // line owns 「正在保存…」 and the detail line stays absent instead of
      // repeating it (the JSON slot itself stays frozen).
      expect(saving.status, isNull);
      expect(
        [
          saving.stateLabel,
          saving.status,
        ].whereType<String>().where((line) => line.contains('正在保存')),
        hasLength(1),
        reason: 'only the state line may spell the save operation',
      );
    });

    test('busy follows connecting/phase-busy/blocksRecordingControl', () {
      final c = _controller();
      expect(MenuBarSnapshot.fromController(c).busy, isFalse);

      c.phase = AppPhase.connecting;
      expect(MenuBarSnapshot.fromController(c).busy, isTrue);

      c.phase = AppPhase.busy;
      expect(MenuBarSnapshot.fromController(c).busy, isTrue);
      expect(c.blocksRecordingControl, isTrue);
      expect(MenuBarSnapshot.fromController(c).busy, c.blocksRecordingControl);

      c.phase = AppPhase.ready;
      expect(MenuBarSnapshot.fromController(c).busy, isFalse);
      expect(MenuBarSnapshot.fromController(c).busy, c.blocksRecordingControl);

      c.phase = AppPhase.idle;
      expect(MenuBarSnapshot.fromController(c).scanning, isFalse);
      c.phase = AppPhase.scanning;
      expect(MenuBarSnapshot.fromController(c).scanning, isTrue);
      expect(MenuBarSnapshot.fromController(c).canStopScan, isTrue);
    });

    test('devices output is stable and never reorders controller.devices', () {
      final c = _controller();
      c.devices = [
        _device('low', name: 'D3200', rssi: -90, isD3200: true),
        _device('high', name: 'D3200', rssi: -20, isD3200: true),
      ];
      final originalOrder = c.devices.map((d) => d.id).toList();

      final first = MenuBarSnapshot.fromController(c).toJson();
      final second = MenuBarSnapshot.fromController(c).toJson();

      expect(first, second);
      expect((first['devices']! as List).map((d) => (d as Map)['id']), [
        'high',
        'low',
      ]);
      expect(c.devices.map((d) => d.id).toList(), originalOrder);
    });

    test('stateLabel priority recording > paused > connecting > scanning', () {
      final c = _controller();

      c.phase = AppPhase.scanning;
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在扫描…');

      c.phase = AppPhase.connecting;
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在连接…');

      c
        ..phase = AppPhase.ready
        ..connected = true;
      expect(MenuBarSnapshot.fromController(c).stateLabel, '已连接');

      // paused needs a _currentRecording; use the real start/pause path below.
      c
        ..connected = false
        ..recording = true;
      expect(MenuBarSnapshot.fromController(c).stateLabel, '录音中');

      c.recording = false;
      expect(MenuBarSnapshot.fromController(c).stateLabel, '未连接');
    });
  });

  // The busy header names the operation behind the busy window.
  // `BusyKind` is display-only and derived from structured controller state;
  // these cases pin every kind, the overlap priority, raw-text immunity and
  // the frozen 25-key payload. Wording must never become a capability gate.
  group('busy kind wording', () {
    test('connecting names the handshake once, with no detail line', () {
      final c = _controller()..phase = AppPhase.connecting;

      expect(c.busyKind, BusyKind.connecting);
      final s = MenuBarSnapshot.fromController(c);
      expect(s.busy, isTrue);
      expect(s.stateLabel, '正在连接…');
      expect(s.status, isNull);
      expect(s.toJson().keys.toList(), _topLevelKeys);
    });

    test('the save gate is 正在保存… regardless of the raw status text', () {
      final c = _controller()
        ..phase = AppPhase.busy
        ..statusMessage = '实时录音已保存 202.opus（1.2 KB）';

      expect(c.busyKind, BusyKind.saving);
      final s = MenuBarSnapshot.fromController(c);
      expect(s.stateLabel, '正在保存…');
      expect(s.status, isNull);
    });

    test('the delete lock is 正在删除… and never leaks the file id', () {
      final c = _controller()
        ..deletingDeviceFileIds.add(1783917051)
        ..phase = AppPhase.busy;

      expect(c.busyKind, BusyKind.deleting);
      final s = MenuBarSnapshot.fromController(c);
      expect(s.stateLabel, '正在删除…');
      expect(s.status, isNull);
      expect(s.stateLabel, isNot(contains('1783917051')));
    });

    test('a Wi-Fi export is 正在导出… for transferring and awaitJoin', () {
      final c = _controller()
        ..exportProgress = ExportProgress(phase: ExportPhase.transferring);
      expect(c.busyKind, BusyKind.exporting);
      var s = MenuBarSnapshot.fromController(c);
      expect(s.busy, isTrue);
      expect(s.stateLabel, '正在导出…');
      expect(s.status, isNull);

      // The SoftAP is open but the transfer has not started: still the export
      // session, so the menu must not claim a save while the user joins.
      c.exportProgress = ExportProgress(phase: ExportPhase.awaitJoin);
      expect(c.isExporting, isFalse);
      expect(c.busyKind, BusyKind.exporting);
      s = MenuBarSnapshot.fromController(c);
      expect(s.stateLabel, '正在导出…');
      expect(s.status, isNull);
    });

    test(
      'an offline export keeps the state line and moves the fact to status',
      () {
        final c = _controller()
          ..connected = false
          ..exportProgress = ExportProgress(phase: ExportPhase.transferring);

        expect(c.busyKind, BusyKind.exporting);
        final s = MenuBarSnapshot.fromController(c);
        expect(s.busy, isTrue);
        // 「未连接」 is still the truth for the state column; dropping the detail
        // would hide the running export from the header.
        expect(s.stateLabel, '未连接');
        expect(s.status, '正在导出…');
      },
    );

    test('a BLE download is 正在下载…, not 正在导出…', () {
      // Mirrors `_downloadFileOverBleCore` (`recorder_controller.dart:6335`):
      // the id and the busy phase are published in the same synchronous turn.
      final c = _controller()
        ..downloadingFileId = 7
        ..phase = AppPhase.busy;

      expect(c.busyKind, BusyKind.downloading);
      final s = MenuBarSnapshot.fromController(c);
      expect(s.stateLabel, '正在下载…');
      expect(s.status, isNull);
      expect(s.stateLabel, isNot('正在导出…'));
    });

    test('an in-flight syncTime is 正在同步… until its write returns', () async {
      final ble = _SnapshotFakeBle();
      final c = _controller(ble: ble);
      final gate = Completer<void>();
      ble.hangSyncTime = gate;

      final sync = c.syncTime();
      await _until(
        () => ble.syncTimeWrites == 1,
        reason: 'the sync command reached the wire',
      );
      expect(c.phase, AppPhase.busy);
      expect(c.blocksNewTake, isTrue, reason: 'a write owns the busy gate');
      expect(
        c.busyKind,
        BusyKind.syncing,
        reason: 'syncTime wins over the generic save fallback',
      );
      var s = MenuBarSnapshot.fromController(c);
      expect(s.stateLabel, '正在同步…');
      expect(s.status, isNull);
      expect(s.busy, isTrue);
      expect(s.canStart, isFalse);
      expect(s.toJson().keys.toList(), _topLevelKeys);

      gate.complete();
      await sync;
      await _until(() => c.phase != AppPhase.busy, reason: 'busy released');
      expect(c.busyKind, isNull);
      s = MenuBarSnapshot.fromController(c);
      expect(s.stateLabel, '已连接');
      expect(s.status, isNull);
    });

    test('busy kind priority is connecting > exporting > downloading > '
        'deleting > syncing > saving', () async {
      final c = _controller()
        ..phase = AppPhase.connecting
        ..exportProgress = ExportProgress(phase: ExportPhase.transferring)
        ..downloadingFileId = 7
        ..deletingDeviceFileIds.add(9);
      expect(c.busyKind, BusyKind.connecting);
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在连接…');

      c.phase = AppPhase.busy;
      expect(c.busyKind, BusyKind.exporting);
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在导出…');

      c.exportProgress = ExportProgress();
      expect(c.busyKind, BusyKind.downloading);
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在下载…');

      c.downloadingFileId = null;
      expect(c.busyKind, BusyKind.deleting);
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在删除…');

      c.deletingDeviceFileIds.clear();
      expect(c.busyKind, BusyKind.saving);
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在保存…');

      // A delete lock outranks a pending syncTime; both need the busy phase.
      final ble = _SnapshotFakeBle();
      final syncing = _controller(ble: ble);
      final gate = Completer<void>();
      ble.hangSyncTime = gate;
      final sync = syncing.syncTime();
      await _until(
        () => syncing.phase == AppPhase.busy,
        reason: 'syncTime owns the busy phase',
      );
      expect(syncing.busyKind, BusyKind.syncing);
      syncing.deletingDeviceFileIds.add(9);
      expect(syncing.busyKind, BusyKind.deleting);
      expect(MenuBarSnapshot.fromController(syncing).stateLabel, '正在删除…');
      syncing.deletingDeviceFileIds.remove(9);
      expect(syncing.busyKind, BusyKind.syncing);
      gate.complete();
      await sync;
      expect(syncing.busyKind, isNull);
    });

    test('raw exception text never becomes a busy label', () {
      const raw = 'Bad state: /Users/me/secret.opus';
      final c = _controller()
        ..phase = AppPhase.busy
        ..statusMessage = raw
        ..errorMessage = raw;
      // The `error` row has its own pre-existing channel and is intentionally
      // not asserted here; this case pins that the busy kind and its labels
      // are derived from structured state, never from either raw string.
      final s = MenuBarSnapshot.fromController(c);
      expect(c.busyKind, BusyKind.saving);
      expect(s.stateLabel, '正在保存…');
      expect(s.status, isNull);
      for (final line in [s.stateLabel, s.status ?? '']) {
        expect(line, isNot(contains('secret')));
        expect(line, isNot(contains('/Users')));
        expect(line, isNot(contains('Bad state')));
        expect(line, isNot(contains('Exception')));
      }
    });

    test(
      'a failed sync keeps fixed wording and drops the exception class',
      () async {
        final ble = _SnapshotFakeBle()..syncTimeError = StateError('设备拒绝同步');
        final c = _controller(ble: ble);

        await c.syncTime();
        expect(c.phase, AppPhase.ready);
        expect(c.busyKind, isNull);
        expect(c.errorMessage, '设备拒绝同步。请重试或重新连接设备。');

        final s = MenuBarSnapshot.fromController(c);
        expect(s.busy, isFalse);
        expect(s.stateLabel, '已连接');
        expect(s.status, isNull);
        final text = '${s.stateLabel} ${s.status} ${s.error}';
        expect(text, isNot(contains('StateError')));
        expect(text, isNot(contains('Bad state')));
        expect(text, isNot(contains('Exception')));
      },
    );

    test('every busy kind keeps the frozen 25-key payload', () {
      final cases = <String, void Function(RecorderController)>{
        'connecting': (c) => c.phase = AppPhase.connecting,
        'exporting': (c) =>
            c.exportProgress = ExportProgress(phase: ExportPhase.transferring),
        'downloading': (c) {
          c.downloadingFileId = 7;
          c.phase = AppPhase.busy;
        },
        'deleting': (c) {
          c.deletingDeviceFileIds.add(7);
          c.phase = AppPhase.busy;
        },
        'saving': (c) => c.phase = AppPhase.busy,
      };
      for (final entry in cases.entries) {
        final c = _controller();
        entry.value(c);
        final json = MenuBarSnapshot.fromController(c).toJson();
        expect(json.keys.toList(), _topLevelKeys, reason: entry.key);
        expect(json.containsKey('busyKind'), isFalse, reason: entry.key);
        expect(json.keys, hasLength(25), reason: entry.key);
      }
    });
  });

  group('battery model-level fallback', () {
    test('fresh info with a missing mic battery keeps null', () {
      final c = _controller()
        ..connected = true
        ..info = DeviceInfoModel(charging: false)
        ..lastKnownInfo = DeviceInfoModel(
          battery: 90,
          boxBattery: 80,
          charging: true,
          boxCharging: true,
        );
      final s = MenuBarSnapshot.fromController(c);
      expect(s.micBattery, isNull);
      expect(s.boxBattery, isNull);
      expect(s.micCharging, isFalse);
      expect(s.boxCharging, isFalse);
    });

    test('empty info falls back to lastKnownInfo', () {
      final c = _controller()
        ..connected = true
        ..info = null
        ..lastKnownInfo = DeviceInfoModel(
          battery: 90,
          boxBattery: 80,
          charging: true,
          boxCharging: true,
        );
      final s = MenuBarSnapshot.fromController(c);
      expect(s.micBattery, 90);
      expect(s.boxBattery, 80);
      expect(s.micCharging, isTrue);
      expect(s.boxCharging, isTrue);
    });

    test('offline snapshots still carry the last known battery', () {
      final c = _controller()
        ..connected = false
        ..lastKnownInfo = DeviceInfoModel(battery: 60, boxBattery: 70);
      final s = MenuBarSnapshot.fromController(c);
      expect(s.connected, isFalse);
      expect(s.micBattery, 60);
      expect(s.boxBattery, 70);
    });

    test('short device-info payload parses to null (native 「读取中…」)', () {
      final short = DeviceInfoModel.parsePayload(Uint8List(0));
      expect(short.battery, isNull);
      expect(short.boxBattery, isNull);
      expect(short.charging, isFalse);
      expect(short.boxCharging, isFalse);

      final c = _controller()
        ..connected = true
        ..info = short;
      final s = MenuBarSnapshot.fromController(c);
      expect(s.micBattery, isNull);
      expect(s.boxBattery, isNull);
    });
  });

  test('paused state from the real start/pause path', () async {
    final ble = _SnapshotFakeBle();
    final c = _controller(ble: ble);

    await c.startRecord();
    await c.pauseRecord();

    final s = MenuBarSnapshot.fromController(c);
    expect(s.paused, isTrue);
    expect(s.recording, isFalse);
    expect(s.recording && s.paused, isFalse);
    expect(s.canResume, isTrue);
    expect(s.canStop, isTrue);
    expect(s.canStart, isFalse);
    expect(s.stateLabel, '已暂停');
    expect(c.recordingPaused, isTrue);
  });

  test(
    'a finishing transport keeps start available and shows the queue',
    () async {
      final ble = _SnapshotFakeBle();
      final c = _controller(ble: ble);
      const fileId = 1783917051;
      const path = '/tmp/1783917051.wav';

      await c.startRecord();
      expect(c.recording, isTrue);
      // Status 0 arrived, but the realtime transport for that take is still up.
      // A new press waits for it instead of being refused.
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          active: true,
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      ble.emitStatus(0);
      await Future<void>.delayed(Duration.zero);
      await _until(() => c.phase == AppPhase.ready, reason: 'wire idle again');

      expect(c.recording, isFalse);
      expect(c.recordingPaused, isFalse);
      expect(c.blocksNewTake, isFalse);
      final idle = MenuBarSnapshot.fromController(c);
      expect(idle.busy, isFalse);
      expect(idle.canStart, isTrue);
      expect(idle.canStop, isFalse);
      expect(idle.startQueued, isFalse);
      expect(idle.toJson().keys, _topLevelKeys);

      // The press is accepted into the queue; the panel says what happens next.
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);
      final queued = MenuBarSnapshot.fromController(c);
      expect(queued.busy, isFalse);
      expect(queued.canStart, isTrue);
      // The queued start is cancellable through the stop command, and the
      // frozen 25-key payload keeps carrying that as `canStop` only.
      expect(queued.startQueued, isTrue);
      expect(queued.canStop, isTrue);
      expect(queued.stateLabel, contains('正在保存上一段'));
      expect(queued.status, contains('正在保存上一段'));
      expect(queued.toJson().keys, _topLevelKeys);

      // The stream's final state ends the transport and flushes the queue.
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      await _until(() => c.recording, reason: 'queued start flushed');
      expect(c.startQueued, isFalse);
    },
  );

  test(
    'a live take keeps its elapsed progress line',
    () async {
      final ble = _SnapshotFakeBle();
      final c = _controller(ble: ble);

      await c.startRecord();
      final s = MenuBarSnapshot.fromController(c);
      expect(s.stateLabel, '录音中');
      expect(
        s.status,
        matches(RegExp(r'^(正在收录音频|已录 \d{2}:\d{2})$')),
        reason: 'the progress line must survive any header dedupe',
      );
      expect(s.toJson()['status'], s.status);
    },
  );

  test(
    'finalizing + queued + busy keeps one primary copy and the queue fact',
    () async {
      final ble = _SnapshotFakeBle();
      final c = _controller(ble: ble);
      const fileId = 1783917052;
      const path = '/tmp/1783917052.wav';

      await c.startRecord();
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          active: true,
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      ble.emitStatus(0);
      await Future<void>.delayed(Duration.zero);
      await _until(() => c.phase == AppPhase.ready, reason: 'wire idle again');
      expect(c.recording, isFalse);
      expect(c.realtimeState.active, isTrue, reason: 'transport still up');

      // A device command makes the phase busy while the previous take's
      // transport is still finalizing: the header keeps the save operation
      // once (state line) and the detail line stays absent.
      c.phase = AppPhase.busy;
      expect(c.blocksNewTake, isTrue);
      expect(c.busyKind, BusyKind.saving);
      final finalizingBusy = MenuBarSnapshot.fromController(c);
      expect(finalizingBusy.busy, isTrue);
      expect(finalizingBusy.stateLabel, '正在保存…');
      expect(finalizingBusy.status, isNull);

      // The press is then parked behind the finalizing transport.
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      final s = MenuBarSnapshot.fromController(c);
      expect(s.busy, isTrue);
      expect(s.startQueued, isTrue);
      // The queued start owns the single primary copy; the generic busy label
      // must not become a competing line, and the detail line must add the
      // auto-start fact rather than repeat the operation.
      expect(s.stateLabel, '正在保存上一段…');
      expect(s.status, '正在保存上一段，将自动开始');
      expect(s.stateLabel, isNot('正在保存…'));
      expect(s.status, isNot('正在保存…'));
      expect(s.status, isNot(s.stateLabel));
      expect(s.toJson().keys.toList(), _topLevelKeys);
    },
  );

  test('an offline paused device can scan (连接设备 entry)', () {
    final c = _controller()
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = _device('A');
    // A paused take lives in the controller's session state; the snapshot
    // consumers only need the derived booleans, so use the literal snapshot
    // for the paused row and assert the controller agrees on scan.
    final paused = _snapshot(bound: true, paused: true);
    expect(paused.canScan, isTrue);
    expect(paused.canStart, isFalse);
    expect(paused.canResume, isFalse);
    expect(paused.canStop, isFalse);
    expect(MenuBarSnapshot.fromController(c).canScan, isTrue);
  });
}

class _NoticeSnapshotController extends RecorderController {
  _NoticeSnapshotController() : super(loadPersistedState: false);

  @override
  bool get shouldShowAutoDeleteNotice => true;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

RecorderController _controller({BleService? ble}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
  );
  controller.encryptReady = true;
  controller.connected = true;
  addTearDown(controller.dispose);
  return controller;
}

/// Minimal stand-in: answers the start probe and records commands.
class _SnapshotFakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  bool? deviceInfoRecording = false;

  /// Number of `0x01/0xA6` (syncTime) frames that reached the fake.
  int syncTimeWrites = 0;

  /// When set, the next syncTime write stays pending until completed.
  Completer<void>? hangSyncTime;

  /// When set, the next syncTime write throws it instead of completing.
  Object? syncTimeError;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    if (_frameEquals(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The controller arms the start probe only after this write completes.
        Timer.run(() => _emitDeviceInfo(recording));
      }
      return;
    }
    if (_isSyncTimeFrame(frame)) {
      syncTimeWrites++;
      final error = syncTimeError;
      if (error != null) {
        syncTimeError = null;
        throw error;
      }
      final gate = hangSyncTime;
      if (gate != null) {
        hangSyncTime = null;
        await gate.future;
      }
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  void _emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  /// `0x18/0x82` status frame: 0 stop, 1 recording, 2 pause.
  void emitStatus(int status) => _packets.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: 0x18,
      cmdId: 0x82,
      payload: Uint8List.fromList([status]),
    ),
  );
}

bool _frameEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Frame layout: 5-byte txMagic, then cmdType(5), cmdId(6).
bool _isSyncTimeFrame(List<int> frame) =>
    frame.length > 6 && frame[5] == 0x01 && frame[6] == 0xA6;
