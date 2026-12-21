// BleService user-facing errors (readiness, connect mapping, cancellation and
// not-connected writes) localize in zh and en while keeping BleError kinds,
// exception types and product identifiers.

import 'dart:async';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/fake_ble_transport.dart';

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

BleService _service(FakeBleTransport transport) {
  final service = BleService(transport: transport)
    ..connectSettleDelay = Duration.zero
    ..scanStopSettleDelay = Duration.zero
    ..debugRetryDelay = ((_) => Duration.zero)
    ..debugPlatformStopScan = (() async {})
    ..debugPlatformDisconnect = ((_) async {});
  addTearDown(service.dispose);
  return service;
}

Future<BleError> _expectBleError(Future<void> future) async {
  try {
    await future;
  } on BleError catch (error) {
    return error;
  }
  fail('expected a BleError');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh readiness errors keep the legacy copy and kinds', () async {
    final unsupportedTransport = FakeBleTransport()..supported = false;
    final unsupported = await _expectBleError(
      _service(unsupportedTransport).ensureBluetoothReady(),
    );
    expect(unsupported.kind, BleFailureKind.unsupported);
    expect(unsupported.message, zh.bleErrorUnsupported);

    final permission = await _expectBleError(
      _service(
        FakeBleTransport(
          initialAdapterState: BluetoothAdapterState.unauthorized,
        ),
      ).ensureBluetoothReady(),
    );
    expect(
      permission.kind,
      BleFailureKind.permissionDeniedMacos,
    );
    expect(permission.message, zh.bleErrorPermissionDeniedMacos);

    final unavailable = await _expectBleError(
      _service(
        FakeBleTransport(initialAdapterState: BluetoothAdapterState.unavailable),
      ).ensureBluetoothReady(),
    );
    expect(unavailable.kind, BleFailureKind.unavailable);
    expect(unavailable.message, zh.bleErrorUnavailable);

    final off = await _expectBleError(
      _service(
        FakeBleTransport(initialAdapterState: BluetoothAdapterState.off),
      ).ensureBluetoothReady(),
    );
    expect(off.kind, BleFailureKind.adapterOff);
    expect(off.message, zh.bleErrorAdapterOff);
  });

  test('en readiness errors use generated copy without CJK', () async {
    AppL10n.apply(const Locale('en'));
    final unsupported = await _expectBleError(
      _service(FakeBleTransport()..supported = false).ensureBluetoothReady(),
    );
    expect(unsupported.message, en.bleErrorUnsupported);
    expect(unsupported.message, contains('BLE'));
    expect(_cjk.hasMatch(unsupported.message), isFalse);

    final permission = await _expectBleError(
      _service(
        FakeBleTransport(
          initialAdapterState: BluetoothAdapterState.unauthorized,
        ),
      ).ensureBluetoothReady(),
    );
    expect(permission.message, en.bleErrorPermissionDeniedMacos);
    expect(permission.message, contains('D3200 Bridge'));
    expect(_cjk.hasMatch(permission.message), isFalse);

    final unavailable = await _expectBleError(
      _service(
        FakeBleTransport(initialAdapterState: BluetoothAdapterState.unavailable),
      ).ensureBluetoothReady(),
    );
    expect(unavailable.message, en.bleErrorUnavailable);
    expect(_cjk.hasMatch(unavailable.message), isFalse);

    final off = await _expectBleError(
      _service(
        FakeBleTransport(initialAdapterState: BluetoothAdapterState.off),
      ).ensureBluetoothReady(),
    );
    expect(off.message, en.bleErrorAdapterOff);
    expect(off.message, isNot(zh.bleErrorAdapterOff));
    expect(_cjk.hasMatch(off.message), isFalse);
  });

  test('connect mapping uses localized GATT/timeout copy in both locales',
      () async {
    Future<BleError> connectError(Object failure) async {
      final service = _service(FakeBleTransport());
      service.debugConnectOnce = (device, attempt, maxAttempts) async {
        throw failure;
      };
      return _expectBleError(service.connect('AA:BB:CC:DD:EE:01'));
    }

    final gattZh = await connectError(
      PlatformException(
        code: 'discoverServices',
        message: 'device is disconnected',
      ),
    );
    expect(gattZh.kind, BleFailureKind.mapped);
    expect(gattZh.message, zh.bleErrorGattDisconnected);
    final timeoutZh = await connectError(
      TimeoutException('Timed out waiting for GATT connected state'),
    );
    expect(timeoutZh.message, zh.bleErrorConnectTimeout);

    AppL10n.apply(const Locale('en'));
    final gattEn = await connectError(
      PlatformException(
        code: 'discoverServices',
        message: 'device is disconnected',
      ),
    );
    expect(gattEn.message, en.bleErrorGattDisconnected);
    expect(gattEn.message, contains('GATT'));
    expect(_cjk.hasMatch(gattEn.message), isFalse);
    final timeoutEn = await connectError(
      TimeoutException('Timed out waiting for GATT connected state'),
    );
    expect(timeoutEn.message, en.bleErrorConnectTimeout);
    expect(timeoutEn.message, isNot(zh.bleErrorConnectTimeout));
    expect(_cjk.hasMatch(timeoutEn.message), isFalse);
  });

  test('queued connect cancellation localizes in zh and en', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final gate = Completer<void>();
      final started = Completer<void>();
      final service = _service(FakeBleTransport());
      service.debugConnectOnce = (device, attempt, maxAttempts) async {
        if (!started.isCompleted) started.complete();
        await gate.future;
      };

      final first = service.connect('AA:BB:CC:DD:EE:02');
      await started.future.timeout(const Duration(seconds: 2));
      final second = service.connect('AA:BB:CC:DD:EE:02');
      final expectation = expectLater(
        second,
        throwsA(
          isA<BleError>()
              .having((error) => error.kind, 'kind', BleFailureKind.connectCancelled)
              .having(
                (error) => error.message,
                'message',
                l.bleErrorConnectCancelled,
              ),
        ),
      );
      await service.disconnect();
      await expectation;
      gate.complete();
      await first.timeout(const Duration(seconds: 2));
    }
  });

  test('writeCommand while disconnected returns the localized not-connected copy',
      () async {
    final service = _service(FakeBleTransport());
    final zhError = await _expectBleError(service.writeCommand(const [1]));
    expect(zhError.kind, BleFailureKind.notConnected);
    expect(zhError.message, zh.menuStateDisconnected);

    AppL10n.apply(const Locale('en'));
    final enError = await _expectBleError(service.writeCommand(const [1]));
    expect(enError.message, en.menuStateDisconnected);
    expect(enError.message, isNot(zh.menuStateDisconnected));
    expect(_cjk.hasMatch(enError.message), isFalse);
  });
}
