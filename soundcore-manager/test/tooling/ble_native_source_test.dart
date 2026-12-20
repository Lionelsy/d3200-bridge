// Source-level invariants for the native BLE layer (batch B1).
//
// The native behaviour (state machine, scan dedup, timeouts, writes, channel
// dispatch and payload encoding) is covered by the Swift RunnerTests files in
// `macos/RunnerTests`; `swiftc` and `flutter build macos --debug` remain the
// compile-level gates. This file only pins what can go wrong silently offline:
// a channel name or wire key drifting from the frozen contract, a central
// manager created eagerly or on the main thread, a second file importing
// CoreBluetooth, payload bytes reaching a log line, a source file missing from
// the Xcode project, and a missing Bluetooth entitlement or usage string.
//
// B1 pinned the native layer; batch B2 adds the Dart cutover guard that
// `lib/` and `test/` no longer import the retired BLE plugin; batch B3 adds
// the manifest, lockfile and plugin-registrant guards that the dependency
// itself is gone.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

const List<String> _bleSwiftPaths = <String>[
  'macos/Runner/Ble/BleCentralTypes.swift',
  'macos/Runner/Ble/BleCentralService.swift',
  'macos/Runner/Ble/CoreBluetoothRadio.swift',
  'macos/Runner/Ble/BleChannel.swift',
];

const List<String> _bleSourceNames = <String>[
  'BleChannel.swift',
  'BleCentralService.swift',
  'BleCentralTypes.swift',
  'CoreBluetoothRadio.swift',
];

const List<String> _bleTestPaths = <String>[
  'macos/RunnerTests/BleCentralServiceTests.swift',
  'macos/RunnerTests/BleChannelTests.swift',
  'macos/RunnerTests/BleCentralTypesTests.swift',
];

const List<String> _bleTestNames = <String>[
  'BleCentralServiceTests.swift',
  'BleChannelTests.swift',
  'BleCentralTypesTests.swift',
];

/// Frozen Dart-facing method set on `soundcore/ble` (Dart -> native).
const List<String> _methodChannelMethods = <String>[
  'getAdapterState',
  'subscribe',
  'unsubscribe',
  'startScan',
  'stopScan',
  'getSystemDevices',
  'connect',
  'disconnect',
  'discoverServices',
  'setNotifyValue',
  'writeCharacteristic',
];

/// Frozen native -> Dart push set on `soundcore/ble`.
const List<String> _pushMethods = <String>[
  'adapterStateChanged',
  'scanStateChanged',
  'scanResult',
  'connectionStateChanged',
];

/// Argument keys read from the Dart method-call dictionaries.
const Set<String> _methodArgumentKeys = <String>{
  'timeout_ms',
  'allow_duplicates',
  'with_services',
  'remote_id',
  'service_uuid',
  'characteristic_uuid',
  'enable',
  'value',
  'without_response',
};

/// One entry of the batched `soundcore/ble/notifications` payload. The Dart
/// port fans notifications out by characteristic from these four keys.
const Set<String> _notificationEntryKeys = <String>{
  'remote_id',
  'service_uuid',
  'characteristic_uuid',
  'value',
};

const String _remoteId = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
const String _serviceUuid = '00007777-0000-1000-8000-00805f9b34fb';
const String _characteristicUuid = '00008888-0000-1000-8000-00805f9b34fb';

/// Packages removed from `pubspec.lock` together with the retired BLE plugin
/// in batch B3 (the plugin and its federated/transitive dependencies).
const List<String> _removedBlePackages = <String>[
  'flutter_blue_plus',
  'flutter_blue_plus_android',
  'flutter_blue_plus_darwin',
  'flutter_blue_plus_linux',
  'flutter_blue_plus_platform_interface',
  'flutter_blue_plus_web',
  'flutter_blue_plus_winrt',
  'bluez',
  'dbus',
  'xml',
  'petitparser',
];

String _read(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    fail('missing source file: $path');
  }
  return file.readAsStringSync();
}

/// Returns the package names declared under the top-level `packages:` map of
/// a `pubspec.lock` file. Only two-space-indented keys inside that section are
/// collected so `sdks:` and nested description fields cannot be mistaken for
/// package entries.
Set<String> _lockPackageNames(String lock) {
  final names = <String>{};
  var inPackages = false;
  for (final rawLine in lock.split('\n')) {
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (line.isEmpty || line.startsWith('#')) continue;
    if (!line.startsWith(' ')) {
      inPackages = line == 'packages:';
      continue;
    }
    if (!inPackages) continue;
    final match = RegExp(r'^  ([a-z0-9_]+):$').firstMatch(line);
    if (match != null) {
      names.add(match.group(1)!);
    }
  }
  return names;
}

/// Removes comments (including trailing `//` comments) while keeping string
/// literals verbatim so quoted wire tokens remain visible to code assertions.
String _codeOnly(String source) {
  final out = StringBuffer();
  final lexer = _DartLexer(source);
  while (!lexer.atEnd) {
    if (source.startsWith('//', lexer.index)) {
      lexer.skipLineComment();
      continue;
    }
    if (source.startsWith('/*', lexer.index)) {
      lexer.skipBlockComment();
      continue;
    }
    if (lexer.atStringStart) {
      lexer.scanString(copyOut: out);
      continue;
    }
    out.write(source[lexer.index]);
    lexer.advance(1);
  }
  return out.toString();
}

String _slice(String source, String start, String end) {
  final from = source.indexOf(start);
  if (from < 0) {
    throw StateError('missing anchor: $start');
  }
  final to = source.indexOf(end, from + start.length);
  if (to < 0) {
    throw StateError('missing end anchor: $end');
  }
  return source.substring(from, to);
}

int _count(String source, String needle) => needle.allMatches(source).length;

bool _isDartIdentChar(int codeUnit) =>
    (codeUnit >= 0x30 && codeUnit <= 0x39) ||
    (codeUnit >= 0x41 && codeUnit <= 0x5a) ||
    (codeUnit >= 0x61 && codeUnit <= 0x7a) ||
    codeUnit == 0x5f ||
    codeUnit == 0x24;

bool _startsDartString(String source, int index) {
  if (index >= source.length) return false;
  final codeUnit = source.codeUnitAt(index);
  if (codeUnit == 0x22 || codeUnit == 0x27) return true;
  if ((codeUnit == 0x72 || codeUnit == 0x52) && index + 1 < source.length) {
    final next = source.codeUnitAt(index + 1);
    return next == 0x22 || next == 0x27;
  }
  return false;
}

/// Returns one `path:line: <directive>` entry for every `import`/`export`
/// directive in [source] whose URI (including conditional URIs) starts with
/// `package:flutter_blue_plus`.
///
/// This walks Dart tokens instead of raw text: comments and string literals
/// are skipped, including strings nested inside `${...}` interpolations, so
/// negative string guards such as `isNot(contains('flutter_blue_plus'))` are
/// allowed and a commented-out import can neither fail nor satisfy the guard.
/// Multi-line directives and the federated `flutter_blue_plus_*` packages are
/// covered by the URI prefix.
List<String> _flutterBluePlusDirectives(String path, String source) {
  final offenders = <String>[];
  final lexer = _DartLexer(source);
  while (!lexer.atEnd) {
    if (source.startsWith('//', lexer.index) ||
        source.startsWith('/*', lexer.index)) {
      lexer.skipTrivia();
      continue;
    }
    if (lexer.atStringStart) {
      lexer.scanString();
      continue;
    }
    final codeUnit = source.codeUnitAt(lexer.index);
    if (!_isDartIdentChar(codeUnit)) {
      lexer.advance(1);
      continue;
    }
    final tokenStart = lexer.index;
    while (!lexer.atEnd && _isDartIdentChar(source.codeUnitAt(lexer.index))) {
      lexer.advance(1);
    }
    final word = source.substring(tokenStart, lexer.index);
    if (word != 'import' && word != 'export') continue;
    final directiveLine = lexer.line;
    while (!lexer.atEnd) {
      lexer.skipTrivia();
      if (lexer.atEnd) break;
      if (source.codeUnitAt(lexer.index) == 0x3b) {
        lexer.advance(1);
        break;
      }
      if (lexer.atStringStart) {
        final uri = lexer.scanString();
        if (uri.startsWith('package:flutter_blue_plus')) {
          offenders.add('$path:$directiveLine: $word $uri');
        }
        continue;
      }
      if (_isDartIdentChar(source.codeUnitAt(lexer.index))) {
        while (!lexer.atEnd &&
            _isDartIdentChar(source.codeUnitAt(lexer.index))) {
          lexer.advance(1);
        }
      } else {
        lexer.advance(1);
      }
    }
  }
  return offenders;
}

/// Minimal Dart lexer shared by the source guards: skips comments, tracks
/// line numbers and scans string literals including `${...}` interpolation.
class _DartLexer {
  _DartLexer(this.source);

  final String source;
  int index = 0;
  int line = 1;

  bool get atEnd => index >= source.length;

  bool get atStringStart => _startsDartString(source, index);

  void advance(int count) {
    for (var n = 0; n < count && index < source.length; n++) {
      if (source.codeUnitAt(index) == 0x0a) line += 1;
      index += 1;
    }
  }

  void skipLineComment() {
    while (!atEnd && source.codeUnitAt(index) != 0x0a) {
      advance(1);
    }
  }

  void skipBlockComment() {
    advance(2);
    var depth = 1;
    while (!atEnd && depth > 0) {
      if (source.startsWith('/*', index)) {
        depth += 1;
        advance(2);
      } else if (source.startsWith('*/', index)) {
        depth -= 1;
        advance(2);
      } else {
        advance(1);
      }
    }
  }

  void skipTrivia() {
    while (!atEnd) {
      final codeUnit = source.codeUnitAt(index);
      if (codeUnit == 0x20 ||
          codeUnit == 0x09 ||
          codeUnit == 0x0a ||
          codeUnit == 0x0d) {
        advance(1);
      } else if (source.startsWith('//', index)) {
        skipLineComment();
      } else if (source.startsWith('/*', index)) {
        skipBlockComment();
      } else {
        return;
      }
    }
  }

  /// Scans one string literal. Returns its decoded content; when [copyOut] is
  /// provided the original source text (including `${...}` expressions) is
  /// copied verbatim instead.
  String scanString({StringBuffer? copyOut}) {
    final start = index;
    final raw = _isRawStringAt(index);
    if (raw) advance(1);
    final quote = String.fromCharCode(source.codeUnitAt(index));
    final triple = source.startsWith(quote * 3, index);
    final fence = quote * (triple ? 3 : 1);
    advance(fence.length);
    final buffer = copyOut == null ? StringBuffer() : null;
    while (!atEnd && !source.startsWith(fence, index)) {
      final codeUnit = source.codeUnitAt(index);
      if (!raw && codeUnit == 0x5c) {
        advance(1);
        if (!atEnd) {
          buffer?.write(source[index]);
          advance(1);
        }
      } else if (!raw &&
          codeUnit == 0x24 &&
          index + 1 < source.length &&
          source.codeUnitAt(index + 1) == 0x7b) {
        advance(2); // ${
        skipInterpolationExpression();
      } else {
        buffer?.write(source[index]);
        advance(1);
      }
    }
    if (!atEnd) advance(fence.length);
    if (copyOut != null) {
      copyOut.write(source.substring(start, index));
      return '';
    }
    return buffer!.toString();
  }

  void skipInterpolationExpression() {
    var depth = 1;
    while (!atEnd && depth > 0) {
      if (source.startsWith('//', index)) {
        skipLineComment();
      } else if (source.startsWith('/*', index)) {
        skipBlockComment();
      } else if (atStringStart) {
        scanString();
      } else {
        final codeUnit = source.codeUnitAt(index);
        if (codeUnit == 0x7b) {
          depth += 1;
          advance(1);
        } else if (codeUnit == 0x7d) {
          depth -= 1;
          advance(1);
          if (depth == 0) return;
        } else {
          advance(1);
        }
      }
    }
  }

  bool _isRawStringAt(int at) {
    if (at + 1 >= source.length) return false;
    final codeUnit = source.codeUnitAt(at);
    if (codeUnit != 0x72 && codeUnit != 0x52) return false;
    final next = source.codeUnitAt(at + 1);
    return next == 0x22 || next == 0x27;
  }
}

List<File> _swiftFiles(String directory) {
  final root = Directory(directory);
  if (!root.existsSync()) return const <File>[];
  return root
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => file.path.endsWith('.swift'))
      .toList();
}

/// Extracts dictionary literal keys of the form `"key": value`.
List<String> _quotedKeys(String source) =>
    RegExp(r'"([a-z][a-z0-9_]*)"\s*:')
        .allMatches(source)
        .map((match) => match.group(1)!)
        .toList();

/// Models the Dart port's decoding of one `soundcore/ble/notifications` batch:
/// a `List` of maps with the four contract keys and `Uint8List` values. Used
/// with [sample] values to pin the shape the native channel must produce.
List<Map<String, Object>> _decodeNotificationBatch(Object? payload) {
  if (payload is! List<Object?>) {
    throw const FormatException('notification batch must be a List');
  }
  final result = <Map<String, Object>>[];
  for (final raw in payload) {
    if (raw is! Map<Object?, Object?>) {
      throw const FormatException('notification entry must be a Map');
    }
    final remoteId = raw['remote_id'];
    final serviceUuid = raw['service_uuid'];
    final characteristicUuid = raw['characteristic_uuid'];
    final value = raw['value'];
    if (remoteId is! String ||
        serviceUuid is! String ||
        characteristicUuid is! String ||
        value is! Uint8List) {
      throw const FormatException('notification entry has the wrong shape');
    }
    result.add(<String, Object>{
      'remote_id': remoteId,
      'service_uuid': serviceUuid,
      'characteristic_uuid': characteristicUuid,
      'value': value,
    });
  }
  return result;
}

void main() {
  group('wire protocol agreement', () {
    final channel = _read('macos/Runner/Ble/BleChannel.swift');
    final types = _read('macos/Runner/Ble/BleCentralTypes.swift');
    final service = _read('macos/Runner/Ble/BleCentralService.swift');

    test('both channel names match the frozen contract and are retained', () {
      expect(channel, contains('static let channelName = "soundcore/ble"'));
      expect(
        channel,
        contains(
          'static let notificationChannelName = "soundcore/ble/notifications"',
        ),
      );
      expect(
        RegExp(r'FlutterMethodChannel\(\s*name:\s*Self\.channelName,')
            .hasMatch(channel),
        isTrue,
        reason: 'the method channel must use the soundcore/ble name',
      );
      expect(
        RegExp(
          r'FlutterEventChannel\(\s*name:\s*Self\.notificationChannelName,',
        ).hasMatch(channel),
        isTrue,
        reason:
            'the event channel must use the soundcore/ble/notifications name',
      );
      expect(
        _count(channel, 'private var channel: FlutterMethodChannel?'),
        1,
        reason: 'the method channel must be retained as a stored property',
      );
      expect(
        _count(
          channel,
          'private var notificationChannel: FlutterEventChannel?',
        ),
        1,
        reason: 'the event channel must be retained as a stored property',
      );
      final install = _slice(
        channel,
        'func install(messenger: FlutterBinaryMessenger) {',
        '// MARK: - FlutterStreamHandler',
      );
      final methodHandler = install.indexOf('setMethodCallHandler');
      final methodAssign = install.indexOf('channel = methodChannel');
      final streamHandler = install.indexOf('setStreamHandler(self)');
      final streamAssign = install.indexOf(
        'notificationChannel = streamChannel',
      );
      expect(methodHandler, isNonNegative);
      expect(methodAssign, greaterThan(methodHandler));
      expect(streamHandler, isNonNegative);
      expect(streamAssign, greaterThan(streamHandler));
    });

    test('install only registers the channels; no radio is created there', () {
      final install = _slice(
        channel,
        'func install(messenger: FlutterBinaryMessenger) {',
        '// MARK: - FlutterStreamHandler',
      );
      for (final eager in const <String>[
        'ensureService(',
        'radioFactory(',
        'CoreBluetoothRadio(',
        'CBCentralManager',
      ]) {
        expect(
          install,
          isNot(contains(eager)),
          reason: 'install must stay registration-only; found $eager',
        );
      }
    });

    test('the method dispatch set matches the Dart contract exactly', () {
      final parseBody = _slice(
        channel,
        'private static func parse(method: String, arguments: Any?) -> ParseOutcome {',
        'private static func timeoutValue(',
      );
      final dispatched = RegExp(r'case\s+"([A-Za-z0-9_]+)"\s*:')
          .allMatches(parseBody)
          .map((match) => match.group(1)!)
          .toList();
      expect(dispatched.toSet(), _methodChannelMethods.toSet());
      expect(dispatched, hasLength(_methodChannelMethods.length));
      expect(parseBody, contains('default:\n      return .notImplemented'));
      expect(channel, contains('result(FlutterMethodNotImplemented)'));

      final badArgs = _slice(
        channel,
        'case .badArguments:',
        'case let .call(parsed):',
      );
      expect(badArgs, contains('code: "bad_args"'));
      expect(badArgs, contains('message: "invalid arguments"'));
      expect(badArgs, contains('details: nil'));
    });

    test('the argument key set matches the Dart contract exactly', () {
      final keys = RegExp(r'dictionary\["([a-z][a-z0-9_]*)"\]')
          .allMatches(channel)
          .map((match) => match.group(1)!)
          .toSet();
      expect(keys, _methodArgumentKeys);
    });

    test('push event method names match the Dart contract exactly', () {
      final methodNameBody = _slice(
        types,
        'var methodName: String {',
        'var arguments: [String: Any] {',
      );
      final pushed = RegExp(r'return "([A-Za-z0-9_]+)"')
          .allMatches(methodNameBody)
          .map((match) => match.group(1)!)
          .toList();
      expect(pushed.toSet(), _pushMethods.toSet());
      expect(pushed, hasLength(_pushMethods.length));
      expect(
        RegExp(
          r'channel\.invokeMethod\(\s*event\.methodName,\s*arguments:\s*event\.arguments\s*\{\s*FlutterStandardTypedData\(bytes:\s*\$0\)\s*\}\s*\)',
        ).hasMatch(channel),
        isTrue,
        reason: 'events must push through the method channel with typed data',
      );
    });

    test('method replies and errors use the documented payload shapes', () {
      final adapterReply = _slice(
        channel,
        'case .getAdapterState:',
        'case let .startScan',
      );
      expect(adapterReply, contains('result(["state": state.rawValue])'));

      final systemDevicesPayload = _slice(
        service,
        'static func systemDevicesPayload(',
        '// MARK: - Connection',
      );
      expect(systemDevicesPayload, contains('"devices"'));
      expect(systemDevicesPayload, contains('"remote_id"'));

      final discovered = _slice(
        service,
        'struct BleDiscoveredServices: Equatable {',
        '/// Lifecycle phase',
      );
      expect(_quotedKeys(discovered).toSet(), <String>{
        'remote_id',
        'mtu',
        'services',
      });

      final serviceInfo = _slice(
        types,
        'struct BleServiceInfo: Equatable {',
        '/// Identifies one GATT characteristic',
      );
      expect(_quotedKeys(serviceInfo).toSet(), <String>{
        'uuid',
        'primary',
        'characteristics',
      });

      final characteristicInfo = _slice(
        types,
        'struct BleCharacteristicInfo: Equatable {',
        'struct BleServiceInfo: Equatable {',
      );
      expect(_quotedKeys(characteristicInfo).toSet(), <String>{
        'uuid',
        'properties',
      });

      final properties = _slice(
        types,
        'struct BleCharacteristicProperties: Equatable {',
        'struct BleCharacteristicInfo: Equatable {',
      );
      expect(_quotedKeys(properties).toSet(), <String>{
        'read',
        'write',
        'write_without_response',
        'notify',
        'indicate',
      });

      final advertisements = _slice(
        types,
        'struct BleAdvertisement: Equatable {',
        '/// One notification entry of',
      );
      final advertisementKeys = <String>{
        ..._quotedKeys(advertisements),
        ...RegExp(r'payload\["([a-z][a-z0-9_]*)"\]')
            .allMatches(advertisements)
            .map((match) => match.group(1)!),
      };
      expect(advertisementKeys, <String>{
        'remote_id',
        'platform_name',
        'adv_name',
        'connectable',
        'rssi',
        'tx_power_level',
        'manufacturer_data',
        'service_uuids',
        'service_data',
      });
      expect(
        advertisements,
        contains('"service_data": serviceData.mapValues(encodeData)'),
        reason: 'service data bytes must be encoded individually as typed data',
      );
      expect(
        advertisements,
        contains('payload["manufacturer_data"] = encodeData(manufacturerData)'),
        reason: 'manufacturer data must carry the raw bytes',
      );

      final eventArguments = _slice(
        types,
        'func arguments(encodeData: (Data) -> Any) -> [String: Any] {',
        'static func connected(remoteId: String) -> BleCentralEvent {',
      );
      final eventArgumentKeys = <String>{
        ..._quotedKeys(eventArguments),
        ...RegExp(r'payload\["([a-z][a-z0-9_]*)"\]')
            .allMatches(eventArguments)
            .map((match) => match.group(1)!),
      };
      expect(eventArgumentKeys, <String>{
        'state',
        'is_scanning',
        'scan_id',
        'advertisement',
        'remote_id',
        'disconnect_code',
        'disconnect_description',
      });

      final flutterError = _slice(
        channel,
        'private static func flutterError(',
        '// MARK: - Service lifecycle',
      );
      expect(flutterError, contains('FlutterError('));
      expect(flutterError, contains('code: error.code'));
      expect(flutterError, contains('message: error.message'));
      expect(flutterError, contains('details: error.details'));
    });

    test('business errors use the operation code and exact messages', () {
      final errors = _slice(
        types,
        'struct BleCentralError: Error, Equatable {',
        '/// A CoreBluetooth-side failure reported',
      );
      expect(errors, contains('code: "bad_args"'));
      expect(errors, contains('message: "invalid arguments"'));
      expect(errors, contains('details: nil'));
      expect(errors, contains('message: "device is disconnected"'));
      expect(errors, contains(r'message: "\(operation) timeout"'));
      expect(errors, contains('message: "bluetooth must be turned on"'));
      expect(service, contains('message: "Peripheral not found"'));
      expect(
        service,
        contains(
          r'message: "write payload too large: \(value.count) bytes exceeds \(maxLength) bytes (\(kind))"',
        ),
      );
      expect(
        service,
        contains(
          'let kind = withoutResponse ? "withoutResponse" : "withResponse"',
        ),
      );
    });

    test('the notification EventChannel batches typed entries in order', () {
      final entry = _slice(
        types,
        'func entry(encodeValue: (Data) -> Any) -> [String: Any] {',
        '// MARK: - Method-channel events',
      );
      expect(_quotedKeys(entry).toSet(), _notificationEntryKeys);
      expect(entry, contains('"value": encodeValue(value)'));

      final enqueue = _slice(
        channel,
        'private func enqueueNotifications(_ notifications: [BleNotification]) {',
        'private func flushNotifications() {',
      );
      expect(
        enqueue,
        contains('guard notificationSink != nil else { return }'),
        reason: 'batches must be dropped when nobody listens',
      );
      expect(
        enqueue,
        contains('pendingNotifications.append(contentsOf: notifications)'),
        reason: 'arrival order and per-notification boundaries must be kept',
      );
      expect(enqueue, contains('notificationFlushScheduled'));
      expect(enqueue, contains('pendingNotificationEpoch = mainListenerEpoch'));
      expect(
        channel,
        contains('notificationListenerEpochOnQueue()'),
        reason: 'notifications must be gated by a listener epoch on the BLE queue',
      );
      expect(
        service,
        contains('notificationEpochProvider'),
        reason: 'the service must drop notifications without a listener at arrival',
      );

      final flush = _slice(
        channel,
        'private func flushNotifications() {',
        '// MARK: - Main-thread hop',
      );
      expect(flush, contains('epoch == mainListenerEpoch'));
      expect(
        flush,
        contains('let entries: [[String: Any]] = batch.map { notification in'),
      );
      expect(
        flush,
        contains('notification.entry { FlutterStandardTypedData(bytes: \$0) }'),
        reason: 'every notification value must stay its own typed-data entry',
      );
      expect(flush, contains('sink(entries)'));
      expect(
        flush,
        isNot(contains('joined')),
        reason: 'notification values must never be concatenated',
      );

      // The Dart port will decode exactly this shape into four-key maps. The
      // native keys above and this decoder are pinned to the same constant.
      final sample = <Object?>[
        <Object?, Object?>{
          'remote_id': _remoteId,
          'service_uuid': _serviceUuid,
          'characteristic_uuid': _characteristicUuid,
          'value': Uint8List.fromList(<int>[0x10, 0x20, 0x30]),
        },
        <Object?, Object?>{
          'remote_id': _remoteId,
          'service_uuid': _serviceUuid,
          'characteristic_uuid': _characteristicUuid,
          'value': Uint8List.fromList(<int>[0xaa]),
        },
      ];
      final decoded = _decodeNotificationBatch(sample);
      expect(decoded, hasLength(2));
      expect(decoded[0]['remote_id'], _remoteId);
      expect(decoded[0]['service_uuid'], _serviceUuid);
      expect(decoded[0]['characteristic_uuid'], _characteristicUuid);
      expect(decoded[0]['value'], <int>[0x10, 0x20, 0x30]);
      expect(decoded[1]['value'], <int>[0xaa]);
    });
  });

  group('engine wiring and lazy creation', () {
    final window = _read('macos/Runner/MainFlutterWindow.swift');
    final channel = _read('macos/Runner/Ble/BleChannel.swift');

    test('MainFlutterWindow stores BleChannel and installs it before run', () {
      expect(
        RegExp(r'private\s+let\s+bleChannel\s*=\s*BleChannel\(\)')
            .hasMatch(window),
        isTrue,
        reason: 'bleChannel must be a stored property on MainFlutterWindow',
      );
      expect(
        _count(window, 'bleChannel.install(messenger: messenger)'),
        1,
        reason: 'MainFlutterWindow must install the BLE channel exactly once',
      );
      final awake = _slice(
        window,
        'override func awakeFromNib() {',
        'override func performClose(_ sender: Any?)',
      );
      final wifiInstall = awake.indexOf('wifiChannel.install(messenger:');
      final bleInstall = awake.indexOf(
        'bleChannel.install(messenger: messenger)',
      );
      final superAwake = awake.indexOf('super.awakeFromNib()');
      final run = awake.indexOf('flutterEngine.run(withEntrypoint: nil)');
      expect(wifiInstall, isNonNegative);
      expect(bleInstall, greaterThan(wifiInstall));
      expect(
        bleInstall,
        lessThan(superAwake),
        reason: 'the BLE channel must be installed in awakeFromNib',
      );
      expect(
        bleInstall,
        lessThan(run),
        reason: 'Dart may subscribe or scan immediately after main',
      );
      expect(run, greaterThan(superAwake));
    });

    test('BleChannel exposes the injected queue and radio factory seams', () {
      expect(
        channel,
        contains(
          'static let queueLabel = "io.github.lionelsy.d3200bridge.ble"',
        ),
      );
      expect(
        RegExp(
          r'DispatchQueue\(\s*label:\s*BleChannel\.queueLabel,\s*qos:\s*\.userInitiated\s*\)',
        ).hasMatch(channel),
        isTrue,
        reason: 'the BLE serial queue must use the dedicated label and QoS',
      );
      expect(
        RegExp(
          r'init\(\s*queue:\s*DispatchQueue\s*=\s*DispatchQueue\([^)]*\),\s*radioFactory:\s*@escaping\s*\(DispatchQueue\)\s*->\s*BleRadio\s*=\s*\{\s*CoreBluetoothRadio\(queue:\s*\$0\)\s*\}\s*\)',
          dotAll: true,
        ).hasMatch(channel),
        isTrue,
        reason: 'BleChannel must accept a queue and a radio factory for tests',
      );
    });

    test('the service is created lazily on a method or subscription', () {
      final onListen = _slice(channel, 'func onListen(', 'func onCancel(');
      expect(onListen, contains('notificationSink = events'));
      expect(onListen, contains('cancelTeardownCheck()'));
      expect(onListen, contains('ensureService()'));
      expect(onListen, contains('updateListenerOnQueue(attached: true)'));

      final handle = _slice(
        channel,
        'private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {',
        'private func execute(',
      );
      final parseCall = handle.indexOf('Self.parse(method: call.method');
      final executeCall = handle.indexOf(
        'self.execute(parsed, result: result)',
      );
      expect(parseCall, isNonNegative);
      expect(
        parseCall,
        lessThan(executeCall),
        reason: 'unknown methods and bad arguments must not create a central',
      );
      expect(handle, contains('result(FlutterMethodNotImplemented)'));
      expect(handle, contains('code: "bad_args"'));
      expect(handle, contains('deliverOnMain {'));

      final execute = _slice(
        channel,
        'private func execute(_ parsed: ParsedCall, result: @escaping FlutterResult) {',
        'private static func replyBool(',
      );
      for (final methodCase in const <String>[
        'case .subscribe:',
        'case let .startScan(',
        'case .stopScan:',
        'case let .connect(',
        'case let .discoverServices(',
        'case let .setNotifyValue(',
        'case let .writeCharacteristic(',
      ]) {
        expect(execute, contains(methodCase), reason: 'missing $methodCase');
      }
      expect(
        RegExp(r'ensureService\(\)').allMatches(execute).length,
        greaterThanOrEqualTo(9),
        reason: 'every legal method case must obtain the service through ensureService',
      );

      final ensureService = _slice(
        channel,
        'private func ensureService() -> BleCentralService {',
        'private func cancelTeardownCheck()',
      );
      expect(ensureService, contains('if let service {'));
      expect(ensureService, contains('radioFactory(queue)'));
      expect(ensureService, contains('queue: queue'));
      expect(ensureService, contains('BleCentralService('));
      expect(
        RegExp(r'queue\.sync\s*\{[^}]*radioFactory\(queue\)', dotAll: true)
            .hasMatch(ensureService),
        isTrue,
        reason:
            'the radio factory and BleCentralService must be created on the BLE queue',
      );
    });

    test('unsubscribe and onCancel schedule the 1 s teardown recheck', () {
      expect(channel, contains('static let teardownDelay: TimeInterval = 1.0'));
      final onCancel = _slice(
        channel,
        'func onCancel(',
        '// MARK: - Method channel dispatch',
      );
      expect(onCancel, contains('notificationSink = nil'));
      expect(onCancel, contains('pendingNotifications.removeAll()'));
      expect(onCancel, contains('scheduleTeardownCheck()'));
      expect(onCancel, contains('updateListenerOnQueue(attached: false)'));

      final unsubscribe = _slice(
        channel,
        'case .unsubscribe:',
        'case .getAdapterState:',
      );
      expect(unsubscribe, contains('subscribed = false'));
      expect(unsubscribe, contains('result(true)'));
      expect(unsubscribe, contains('scheduleTeardownCheck()'));

      final teardown = _slice(
        channel,
        'private func teardownIfUnused() {',
        '// MARK: - Events to Dart',
      );
      expect(
        teardown,
        contains('guard !subscribed, notificationSink == nil else { return }'),
      );
      expect(teardown, contains('self.service = nil'));
      expect(teardown, contains('service.shutdown()'));
    });
  });

  group('threading and CoreBluetooth isolation', () {
    final types = _read('macos/Runner/Ble/BleCentralTypes.swift');
    final service = _read('macos/Runner/Ble/BleCentralService.swift');
    final radio = _read('macos/Runner/Ble/CoreBluetoothRadio.swift');
    final channel = _read('macos/Runner/Ble/BleChannel.swift');

    test('only CoreBluetoothRadio imports CoreBluetooth', () {
      final importPattern = RegExp(
        r'^\s*import\s+CoreBluetooth\b',
        multiLine: true,
      );
      final importers =
          <File>[
                ..._swiftFiles('macos/Runner'),
                ..._swiftFiles('macos/RunnerTests'),
              ]
              .where(
                (file) =>
                    importPattern.hasMatch(_codeOnly(file.readAsStringSync())),
              )
              .map((file) => file.path.replaceAll('\\', '/'))
              .toList()
            ..sort();
      expect(importers, <String>['macos/Runner/Ble/CoreBluetoothRadio.swift']);
      for (final source in <String>[types, service, channel]) {
        expect(
          _codeOnly(source),
          isNot(contains('import CoreBluetooth')),
          reason: 'only CoreBluetoothRadio may depend on CoreBluetooth',
        );
      }
    });

    test('the state machine and CoreBluetooth adapter never touch main', () {
      for (final entry in <String, String>{
        'BleCentralTypes.swift': types,
        'BleCentralService.swift': service,
        'CoreBluetoothRadio.swift': radio,
      }.entries) {
        final code = _codeOnly(entry.value);
        expect(
          code,
          isNot(contains('DispatchQueue.main')),
          reason: '${entry.key} must stay on the BLE serial queue',
        );
        expect(
          code,
          isNot(contains('OperationQueue.main')),
          reason: '${entry.key} must stay on the BLE serial queue',
        );
      }
    });

    test('BleChannel hops to main only at the Flutter boundary', () {
      // BleCentralService and CoreBluetoothRadio stay entirely on the BLE
      // serial queue. BleChannel may use DispatchQueue.main only for Flutter
      // callbacks/replies (via deliverOnMain) and notification-turn scheduling;
      // channel install, parsing and radio/service creation stay off main.
      final initBody = _slice(channel, '  init(', '  deinit {');
      final installBody = _slice(
        channel,
        'func install(messenger: FlutterBinaryMessenger) {',
        '// MARK: - FlutterStreamHandler',
      );
      final ensureService = _slice(
        channel,
        'private func ensureService() -> BleCentralService {',
        'private func cancelTeardownCheck()',
      );
      final parseBody = _slice(
        channel,
        'private static func parse(method: String, arguments: Any?) -> ParseOutcome {',
        'private static func timeoutValue(',
      );
      for (final body in <String>[
        initBody,
        installBody,
        ensureService,
        parseBody,
      ]) {
        expect(
          body,
          isNot(contains('DispatchQueue.main')),
          reason: 'BLE state creation and channel parsing must stay off main',
        );
      }
      expect(
        channel,
        isNot(contains('CBCentralManager')),
        reason: 'the central manager belongs to CoreBluetoothRadio only',
      );
      final deliver = _slice(
        channel,
        'private func deliverOnMain(_ block: @escaping () -> Void) {',
        '// MARK: - Argument parsing',
      );
      expect(deliver, contains('Thread.isMainThread'));
      expect(deliver, contains('DispatchQueue.main.async(execute: block)'));
    });

    test('the radio creates its central lazily on the injected BLE queue', () {
      expect(
        radio,
        contains(
          'static let restoreIdentifier = "io.github.lionelsy.d3200bridge.ble.central"',
        ),
      );
      final initBody = _slice(
        radio,
        '  init(queue: DispatchQueue) {',
        '  var state: BleAdapterState {',
      );
      expect(
        initBody,
        contains('CBCentralManagerOptionShowPowerAlertKey: true'),
      );
      expect(
        initBody,
        contains(
          'CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier',
        ),
      );
      expect(
        RegExp(
          r'CBCentralManager\(\s*delegate:\s*self,\s*queue:\s*queue,\s*options:\s*options\s*\)',
        ).hasMatch(initBody),
        isTrue,
        reason: 'callbacks must arrive on the injected BLE serial queue',
      );
      expect(initBody, isNot(contains('queue: nil')));
    });

    test('willRestoreState retains peers without auto-reconnecting', () {
      final restore = _slice(
        radio,
        'func centralManager(\n    _ central: CBCentralManager,\n    willRestoreState dict: [String: Any]\n  ) {',
        'func centralManager(\n    _ central: CBCentralManager,\n    didDiscover peripheral: CBPeripheral,',
      );
      expect(restore, contains('CBCentralManagerRestoredStatePeripheralsKey'));
      expect(restore, contains('knownPeers[id] = peripheral'));
      expect(restore, contains('peripheral.delegate = self'));
      expect(restore, contains('peripheral.state == .connected'));
      expect(restore, contains('Self.restoredActions(for:'));
      expect(restore, contains('case .publishConnected:'));
      expect(restore, contains('case .retainIdle:'));
      expect(restore, contains('radioDidConnect(remoteId: id, attempt: nil)'));
      expect(
        restore,
        isNot(contains('central.connect(')),
        reason:
            'restored but disconnected peers must not reconnect automatically',
      );
    });

    test(
      'the BleRadio protocol carries the event sink and write-ready query',
      () {
        final radioProtocol = types.substring(
          types.indexOf('protocol BleRadio: AnyObject {'),
        );
        expect(radioProtocol, isNotEmpty);
        expect(
          radioProtocol,
          contains('var eventSink: BleRadioEventSink? { get set }'),
        );
        expect(
          radioProtocol,
          contains(
            'func canSendWriteWithoutResponse(remoteId: String) -> Bool',
          ),
        );
        expect(
          radioProtocol,
          contains('func connect(remoteId: String, attempt: Int) -> Bool'),
        );
        expect(
          types,
          contains('func radioDidConnect(remoteId: String, attempt: Int?)'),
        );
        expect(
          types,
          contains('attempt: Int?'),
          reason: 'connection callbacks must carry attempt identity',
        );
        expect(
          service,
          contains('attempt: generation'),
          reason: 'the service must tag each connect with its generation',
        );
        expect(
          service,
          contains('attempt != session.generation'),
          reason: 'stale connection callbacks must be filtered by generation',
        );
        final radioClass = _slice(
          radio,
          'final class CoreBluetoothRadio:',
          '  // MARK: - Scanning',
        );
        expect(
          radioClass,
          contains('private weak var eventSinkStorage: BleRadioEventSink?'),
        );
        expect(
          radioClass,
          contains('var eventSink: BleRadioEventSink? {'),
        );
        expect(
          radioClass,
          contains('onQueueSync { self.attachEventSink(newValue) }'),
          reason: 'eventSink must only be mutated on the BLE queue',
        );
        expect(
          radioClass,
          isNot(contains('didSet')),
          reason: 'no off-queue didSet may inspect pendingDeliveries',
        );
        expect(
          radio,
          contains('if let sink = eventSinkStorage'),
          reason: 'emit must read the queue-confined sink storage',
        );
        expect(
          radioClass,
          contains('var pendingReconnect: Int?'),
          reason: 'new attempts defer until the cancelled attempt completes',
        );
        final terminal = _slice(
          radio,
          'private func handleTerminalFailure(',
          'private func emitTerminal(',
        );
        final promote = terminal.indexOf(
          'peerLinks[id] = PeerLink(phase: .connecting, attempt: reconnect)',
        );
        final drop = terminal.indexOf(
          'dropPeer(id, peripheral: peripheral)',
        );
        expect(
          promote,
          isNonNegative,
          reason: 'a deferred reconnect must keep the peer and connect it',
        );
        expect(
          drop,
          greaterThan(promote),
          reason:
              'the peer must not be dropped while a newer connect attempt is pending',
        );
        expect(
          terminal,
          contains('central.connect(peripheral, options: nil)'),
        );
        expect(
          radio,
          contains(
            'func canSendWriteWithoutResponse(remoteId: String) -> Bool',
          ),
        );
        expect(
          service,
          contains('radio.canSendWriteWithoutResponse(remoteId: canonicalId)'),
        );
      },
    );
  });

  group('logging hygiene and clean room', () {
    final sources = <String, String>{
      for (final path in _bleSwiftPaths) path: _read(path),
    };

    test('BLE native sources never name the retired third-party plugin', () {
      for (final entry in sources.entries) {
        final lowered = entry.value.toLowerCase();
        expect(
          lowered,
          isNot(contains('flutter_blue_plus')),
          reason: '${entry.key} must not reference the retired plugin',
        );
        expect(
          lowered,
          isNot(contains('flutterblueplus')),
          reason: '${entry.key} must not reference the retired plugin',
        );
      }
    });

    test('native log lines never interpolate payload bytes', () {
      final logLine = RegExp(
        r'\b(?:NSLog|print|os_log|Logger|debugPrint)\s*\(',
      );
      final interpolation = RegExp(r'\\\(([^)]*)\)');
      final sensitive = RegExp(
        r'(?:^|[^A-Za-z0-9_])(?:value|values|bytes|data|payload|ssid|password|secret)(?:$|[^A-Za-z0-9_])',
        caseSensitive: false,
      );
      final formatArgument = RegExp(
        r',\s*(?:value|values|bytes|data|payload|ssid|password|secret)\b',
        caseSensitive: false,
      );

      var logCount = 0;
      for (final entry in sources.entries) {
        for (final line in entry.value.split('\n')) {
          if (!logLine.hasMatch(line)) continue;
          logCount += 1;
          for (final match in interpolation.allMatches(line)) {
            expect(
              sensitive.hasMatch(match.group(1)!),
              isFalse,
              reason:
                  '${entry.key} interpolates payload data into a log: $line',
            );
          }
          expect(
            formatArgument.hasMatch(line),
            isFalse,
            reason: '${entry.key} passes payload data as a log argument: $line',
          );
          expect(
            line,
            isNot(contains('base64')),
            reason: '${entry.key} must not encode bytes into a log: $line',
          );
          expect(
            line,
            isNot(contains('String(data:')),
            reason: '${entry.key} must not stringify bytes into a log: $line',
          );
        }
      }
      expect(
        logCount,
        greaterThan(0),
        reason: 'the log scan must see real log statements, not an empty set',
      );
    });

    test('the native BLE tests exist and never create a real central', () {
      for (final path in _bleTestPaths) {
        final source = _read(path);
        expect(source, contains('import XCTest'));
        expect(source, contains('@testable import Soundcore_Manager'));
        final code = _codeOnly(source);
        expect(
          code,
          isNot(contains('CBCentralManager')),
          reason: '$path must be driven by a fake radio, never a real central',
        );
        expect(
          code,
          isNot(contains('import CoreBluetooth')),
          reason: '$path must not depend on CoreBluetooth',
        );
      }
    });
  });

  group('Xcode project and platform configuration', () {
    final project = _read('macos/Runner.xcodeproj/project.pbxproj');

    test('all four sources and three tests are registered in every section', () {
      const reservedSuffixes = <String>{
        '01',
        '03',
        '04',
        '05',
        '06',
        '07',
        '08',
        '09',
        '0A',
        '0B',
        '0C',
        '0D',
        '0E',
        '0F',
        '10',
      };
      expect(
        project,
        isNot(contains('A1B2C3D4E5F60718293A4D02')),
        reason: '4D02 is outside the reserved Appendix D ID set',
      );
      for (final match
          in RegExp(r'A1B2C3D4E5F60718293A4D([0-9A-F]{2})')
              .allMatches(project)) {
        expect(
          reservedSuffixes,
          contains(match.group(1)),
          reason:
              'A1B2C3D4E5F60718293A4D${match.group(1)} is outside the reserved D01/D03-D10 set',
        );
      }

      final usedIds = <String>{};
      String reserveId(String id, String owner) {
        final match = RegExp(r'^A1B2C3D4E5F60718293A4D([0-9A-F]{2})$')
            .firstMatch(id);
        expect(
          match != null && reservedSuffixes.contains(match.group(1)),
          isTrue,
          reason:
              '$owner uses $id outside the reserved D01/D03-D10 ID set',
        );
        expect(usedIds.add(id), isTrue, reason: '$id is reused by $owner');
        return id;
      }

      final refIds = <String, String>{};
      final buildIds = <String, String>{};
      for (final name in <String>[..._bleSourceNames, ..._bleTestNames]) {
        final escaped = RegExp.escape(name);
        final refMatches = RegExp(
          '([0-9A-F]{24}) /\\* $escaped \\*/ = \\{isa = PBXFileReference;[^\\n]*path = $escaped;[^\\n]*\\};',
        ).allMatches(project).toList();
        expect(
          refMatches,
          hasLength(1),
          reason: '$name needs exactly one PBXFileReference',
        );
        final refId = reserveId(
          refMatches.single.group(1)!,
          '$name file reference',
        );
        refIds[name] = refId;

        final buildMatches = RegExp(
          '([0-9A-F]{24}) /\\* $escaped in Sources \\*/ = \\{isa = PBXBuildFile; fileRef = ([0-9A-F]{24}) /\\* $escaped \\*/; \\};',
        ).allMatches(project).toList();
        expect(
          buildMatches,
          hasLength(1),
          reason: '$name needs exactly one PBXBuildFile',
        );
        final buildId = reserveId(
          buildMatches.single.group(1)!,
          '$name build file',
        );
        final refValue = int.parse(refId.substring(refId.length - 2), radix: 16);
        final buildValue =
            int.parse(buildId.substring(buildId.length - 2), radix: 16);
        expect(
          buildValue,
          refValue + 1,
          reason: '$name must pair build = ref + 1 per Appendix D',
        );
        expect(
          buildMatches.single.group(2),
          refId,
          reason: '$name build file must point at its file reference',
        );
        buildIds[name] = buildId;

        expect(
          _count(project, '$name in Sources'),
          2,
          reason:
              '$name needs exactly one build-file definition and one sources-phase entry',
        );
      }

      final phases = RegExp(
        r'[0-9A-F]{24} /\* Sources \*/ = \{\s*isa = PBXSourcesBuildPhase;.*?\n\t\t\};',
        dotAll: true,
      ).allMatches(project).map((match) => match.group(0)!).toList();
      final runnerSources = phases
          .where(
            (phase) => phase.contains('MainFlutterWindow.swift in Sources'),
          )
          .toList();
      final testSources = phases
          .where((phase) => phase.contains('RunnerTests.swift in Sources'))
          .toList();
      expect(runnerSources, hasLength(1));
      expect(testSources, hasLength(1));
      expect(identical(runnerSources.single, testSources.single), isFalse);

      for (final name in _bleSourceNames) {
        expect(
          runnerSources.single,
          contains('${buildIds[name]} /* $name in Sources */'),
          reason: '$name must be in the Runner target sources phase',
        );
        expect(
          testSources.single,
          isNot(contains('$name in Sources')),
          reason: '$name must not be in the RunnerTests target',
        );
      }
      for (final name in _bleTestNames) {
        expect(
          testSources.single,
          contains('${buildIds[name]} /* $name in Sources */'),
          reason: '$name must be in the RunnerTests target sources phase',
        );
        expect(
          runnerSources.single,
          isNot(contains('$name in Sources')),
          reason: '$name must not be in the Runner app target',
        );
      }

      final bleGroupMatch = RegExp(
        r'([0-9A-F]{24}) /\* Ble \*/ = \{\s*isa = PBXGroup;\s*children = \((.*?)\);\s*path = Ble;\s*sourceTree = "<group>";\s*\};',
        dotAll: true,
      ).firstMatch(project);
      expect(bleGroupMatch, isNotNull, reason: 'the Ble group must exist');
      final bleGroupId = reserveId(bleGroupMatch!.group(1)!, 'Ble group');
      final bleChildren = bleGroupMatch.group(2)!;
      for (final name in _bleSourceNames) {
        expect(
          bleChildren,
          contains('${refIds[name]} /* $name */'),
          reason: '$name must be a child of the Ble group',
        );
      }

      final runnerGroup = RegExp(
        r'[0-9A-F]{24} /\* Runner \*/ = \{\s*isa = PBXGroup;.*?path = Runner;.*?\n\t\t\};',
        dotAll: true,
      ).firstMatch(project)?.group(0);
      expect(runnerGroup, isNotNull);
      expect(
        runnerGroup!,
        contains('$bleGroupId /* Ble */'),
        reason: 'the Runner group must reference the Ble group',
      );

      final runnerTestsGroup = RegExp(
        r'[0-9A-F]{24} /\* RunnerTests \*/ = \{\s*isa = PBXGroup;.*?path = RunnerTests;.*?\n\t\t\};',
        dotAll: true,
      ).firstMatch(project)?.group(0);
      expect(runnerTestsGroup, isNotNull);
      for (final name in _bleTestNames) {
        expect(
          runnerTestsGroup!,
          contains('${refIds[name]} /* $name */'),
          reason: '$name must be a child of the RunnerTests group',
        );
      }
    });

    test('both entitlements grant the Bluetooth device capability', () {
      final pattern = RegExp(
        r'<key>\s*com\.apple\.security\.device\.bluetooth\s*</key>\s*<true\s*/>',
      );
      for (final path in const <String>[
        'macos/Runner/DebugProfile.entitlements',
        'macos/Runner/Release.entitlements',
      ]) {
        expect(
          pattern.allMatches(_read(path)),
          hasLength(1),
          reason:
              '$path must contain com.apple.security.device.bluetooth = true',
        );
      }
    });

    test('Info.plist carries a non-empty Bluetooth usage description', () {
      final plist = _read('macos/Runner/Info.plist');
      String? plistString(String key) =>
          RegExp('<key>${RegExp.escape(key)}</key>\\s*<string>([^<]*)</string>')
              .firstMatch(plist)
              ?.group(1)
              ?.trim();

      final always = plistString('NSBluetoothAlwaysUsageDescription');
      expect(
        always,
        isNotNull,
        reason: 'macOS requires NSBluetoothAlwaysUsageDescription',
      );
      expect(always, isNotEmpty);
      expect(always!.toLowerCase(), contains('bluetooth'));

      final peripheral = plistString('NSBluetoothPeripheralUsageDescription');
      if (peripheral != null) {
        expect(peripheral, isNotEmpty);
      }
    });
  });
  group('Dart transport agreement (batch B2)', () {
    final transport = _read('lib/ble/transport/method_channel_ble_transport.dart');

    test('the Dart transport uses the native channel and method names', () {
      expect(
        transport,
        contains("static const String methodChannelName = 'soundcore/ble';"),
      );
      expect(
        transport,
        contains(
          "static const String notificationChannelName = "
          "'soundcore/ble/notifications';",
        ),
      );
      final code = _codeOnly(transport);
      for (final method in _methodChannelMethods) {
        expect(
          code,
          contains("'$method'"),
          reason: 'the Dart transport must call soundcore/ble/$method',
        );
      }
      for (final push in _pushMethods) {
        expect(
          code,
          contains("'$push'"),
          reason: 'the Dart transport must handle the $push push',
        );
      }
      for (final key in <String>{
        ..._methodArgumentKeys,
        ..._notificationEntryKeys,
      }) {
        expect(
          code,
          contains("'$key'"),
          reason: 'the Dart transport must encode/decode the $key wire key',
        );
      }
    });

    test('the Dart BLE layer never names the retired third-party plugin', () {
      // Every Dart file under lib/ble and test/ble is checked recursively;
      // the one negative-guard test that asserts the absence of the plugin
      // name is exempt.
      const exempt = <String>{'test/ble/ble_scan_batch_test.dart'};
      final offenders = <String>[];
      for (final root in const <String>['lib/ble', 'test/ble']) {
        final directory = Directory(root);
        expect(directory.existsSync(), isTrue, reason: 'missing $root');
        final files = directory
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        for (final file in files) {
          final path = file.path.replaceAll('\\', '/');
          if (exempt.contains(path)) continue;
          final source = file.readAsStringSync().toLowerCase();
          if (source.contains('flutter_blue_plus') ||
              source.contains('flutterblueplus')) {
            offenders.add(file.path);
          }
        }
      }
      expect(
        offenders,
        isEmpty,
        reason: 'lib/ble and test/ble must not reference the retired plugin',
      );
    });

    test('lib and test no longer import the retired BLE plugin', () {
      final offenders = <String>[];
      for (final root in const <String>['lib', 'test']) {
        final directory = Directory(root);
        expect(directory.existsSync(), isTrue, reason: 'missing $root');
        final files = directory
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        for (final file in files) {
          offenders.addAll(
            _flutterBluePlusDirectives(file.path, file.readAsStringSync()),
          );
        }
      }
      expect(
        offenders,
        isEmpty,
        reason: 'lib/ and test/ must import local BLE types/transport instead',
      );
    });

    test('the Dart import guard ignores comments and string guards', () {
      expect(
        _flutterBluePlusDirectives(
          'fixture.dart',
          "import 'package:" "flutter_blue_plus/flutter_blue_plus.dart';\n",
        ),
        isNotEmpty,
      );
      expect(
        _flutterBluePlusDirectives(
          'fixture.dart',
          'import\n'
          "  'package:flutter_blue_plus_platform_interface/"
          "platform_interface.dart';\n",
        ),
        isNotEmpty,
      );
      expect(
        _flutterBluePlusDirectives(
          'fixture.dart',
          "// import 'package:" "flutter_blue_plus/flutter_blue_plus.dart';\n"
          "/*\n"
          "import 'package:" "flutter_blue_plus/flutter_blue_plus.dart';\n"
          "*/\n"
          "const guard = \"import 'package:" "flutter_blue_plus/a.dart'\";\n"
          "final ok = !text.contains('flutter_blue_plus');\n",
        ),
        isEmpty,
      );
      // An interpolation containing a nested string must not terminate the
      // outer string early (which would misread `import`/the package as code).
      expect(
        _flutterBluePlusDirectives(
          'fixture.dart',
          "final s = '\${'import'} ' 'package:" "flutter_blue_plus/x.dart';\n"
          "final t = '\${pair['key']}';\n",
        ),
        isEmpty,
      );
    });

    test('the Dart code guard strips trailing comments but keeps strings', () {
      final code = _codeOnly(
        "Future<void> x() { invoke('other'); } // 'getAdapterState'\n"
        "const s = 'a//b'; // gone\n",
      );
      expect(code, contains("invoke('other')"));
      expect(code, contains("'a//b'"));
      expect(code, isNot(contains("'getAdapterState'")));
      expect(code, isNot(contains('gone')));
    });
  });

  group('dependency removal (batch B3)', () {
    test(
      'manifest, lockfile and plugin registrant drop the retired plugin',
      () {
        for (final path in const <String>[
          'pubspec.yaml',
          'pubspec.lock',
          'macos/Flutter/GeneratedPluginRegistrant.swift',
        ]) {
          final source = _read(path);
          for (final token in const <String>[
            'flutter_blue_plus',
            'FlutterBluePlus',
          ]) {
            expect(
              source,
              isNot(contains(token)),
              reason: '$path must not reference $token',
            );
          }
          final lowered = source.toLowerCase();
          expect(
            lowered,
            isNot(contains('flutter_blue_plus')),
            reason: '$path must not reference the retired plugin',
          );
          expect(
            lowered,
            isNot(contains('flutterblueplus')),
            reason: '$path must not reference the retired plugin',
          );
        }
      },
    );

    test('the lockfile no longer contains the 11 retired BLE packages', () {
      final packages = _lockPackageNames(_read('pubspec.lock'));
      expect(
        packages,
        containsAll(<String>['flutter', 'flutter_test', 'pointycastle']),
        reason: 'the lockfile parser must see real package entries',
      );
      for (final package in _removedBlePackages) {
        expect(
          packages,
          isNot(contains(package)),
          reason: 'pubspec.lock must not contain the retired package $package',
        );
      }
    });
  });
}
