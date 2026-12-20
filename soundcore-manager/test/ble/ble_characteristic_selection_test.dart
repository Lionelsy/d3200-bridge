// GATT characteristic selection.
//
// The transport may only bind to a characteristic that provably belongs to the
// recorder: the exact protocol UUIDs (0x7777 write / 0x8888 notify) are
// protocol constants and may live in any service a firmware exposes, but the
// "any writable characteristic" fallback must stay inside the D3200 service.
// Binding it to an unrelated GATT service would silently write commands the
// device never reads (or subscribe to somebody else's notifications).
//
// The selection is a pure function over discovered services, so these are host
// tests with local fakes: no platform channel, no device.

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/ble/transport/ble_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// A service with the given [uuid] and characteristics.
class _Service implements BleGattService {
  _Service(this.uuid, this.characteristics);

  @override
  final Guid uuid;

  @override
  final List<BleGattCharacteristic> characteristics;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

/// A characteristic with a fixed UUID and property set.
class _Characteristic implements BleGattCharacteristic {
  _Characteristic(this.uuid, this._properties);

  @override
  final Guid uuid;

  final CharacteristicProperties _properties;

  @override
  CharacteristicProperties get properties => _properties;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

const _writable = CharacteristicProperties(write: true);
const _notifiable = CharacteristicProperties(notify: true);

final _unrelatedService = Guid('0000180f-0000-1000-8000-00805f9b34fb');
final _arbitraryWritable = Guid('0000abcd-0000-1000-8000-00805f9b34fb');
final _arbitraryNotifiable = Guid('0000ef01-0000-1000-8000-00805f9b34fb');

void main() {
  test('the fallback never binds a characteristic outside the D3200 service',
      () {
    final selected = BleService.debugSelectCharacteristics([
      _Service(_unrelatedService, [
        _Characteristic(_arbitraryWritable, _writable),
        _Characteristic(_arbitraryNotifiable, _notifiable),
      ]),
      _Service(Guid('0000180a-0000-1000-8000-00805f9b34fb'), [
        _Characteristic(Guid('00002a29-0000-1000-8000-00805f9b34fb'), _writable),
      ]),
    ]);

    expect(
      selected.write,
      isNull,
      reason: 'an unrelated service is not the recorder transport',
    );
    expect(
      selected.notify,
      isNull,
      reason: 'subscribing to a foreign service can never receive slices',
    );
  });

  test('the fallback prefers any characteristic inside the D3200 service', () {
    final write = _Characteristic(_arbitraryWritable, _writable);
    final notify = _Characteristic(_arbitraryNotifiable, _notifiable);
    final foreignWrite = _Characteristic(
      Guid('0000f00d-0000-1000-8000-00805f9b34fb'),
      _writable,
    );

    final selected = BleService.debugSelectCharacteristics([
      _Service(_unrelatedService, [
        foreignWrite,
        _Characteristic(_arbitraryNotifiable, _notifiable),
      ]),
      _Service(AnkerUuids.d3200Service, [write, notify]),
    ]);

    expect(selected.write, same(write));
    expect(selected.notify, same(notify));
  });

  test('exact protocol uuids still win across services', () {
    final protocolWrite = _Characteristic(AnkerUuids.write, _writable);
    final protocolNotify = _Characteristic(AnkerUuids.readNotify, _notifiable);
    final arbitraryWrite = _Characteristic(_arbitraryWritable, _writable);
    final arbitraryNotify = _Characteristic(_arbitraryNotifiable, _notifiable);

    final selected = BleService.debugSelectCharacteristics([
      // The D3200 service comes second, so ordering alone cannot explain the
      // result: the protocol UUIDs are matched wherever the firmware put them.
      _Service(_unrelatedService, [protocolWrite, protocolNotify]),
      _Service(AnkerUuids.d3200Service, [arbitraryWrite, arbitraryNotify]),
    ]);

    expect(selected.write, same(protocolWrite));
    expect(selected.notify, same(protocolNotify));
  });

  test('a missing half is not borrowed from an unrelated service', () {
    final protocolWrite = _Characteristic(AnkerUuids.write, _writable);
    final foreignNotify = _Characteristic(_arbitraryNotifiable, _notifiable);

    final selected = BleService.debugSelectCharacteristics([
      _Service(AnkerUuids.d3200Service, [protocolWrite]),
      _Service(_unrelatedService, [foreignNotify]),
    ]);

    expect(selected.write, same(protocolWrite));
    expect(
      selected.notify,
      isNull,
      reason: 'the fallback may only fill the gap from the D3200 service',
    );
  });

  test('a read-only characteristic is not a notify target', () {
    final write = _Characteristic(_arbitraryWritable, _writable);
    final readOnly = _Characteristic(
      _arbitraryNotifiable,
      const CharacteristicProperties(read: true),
    );

    final selected = BleService.debugSelectCharacteristics([
      _Service(AnkerUuids.d3200Service, [write, readOnly]),
    ]);

    expect(selected.write, same(write));
    expect(
      selected.notify,
      isNull,
      reason: 'properties.read alone cannot subscribe to value updates',
    );
  });

  test('a write-without-response characteristic is a valid transport', () {
    final write = _Characteristic(
      _arbitraryWritable,
      const CharacteristicProperties(writeWithoutResponse: true),
    );
    final notify = _Characteristic(
      _arbitraryNotifiable,
      const CharacteristicProperties(indicate: true),
    );

    final selected = BleService.debugSelectCharacteristics([
      _Service(AnkerUuids.d3200Service, [write, notify]),
    ]);

    expect(selected.write, same(write));
    expect(selected.notify, same(notify));
  });

  test('an empty discovery selects nothing', () {
    final selected = BleService.debugSelectCharacteristics(const []);
    expect(selected.write, isNull);
    expect(selected.notify, isNull);
  });
}
