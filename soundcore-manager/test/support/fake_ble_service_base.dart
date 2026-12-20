import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/protocol/frame.dart';

import 'fake_ble_transport.dart';

/// Shared packet/connection plumbing for test [BleService] stand-ins.
///
/// The broadcast controllers keep [BleService]'s semantics: listeners only see
/// events emitted after they subscribe. Subclasses still own disposal of
/// [packetController] and [connectionController].
///
/// The inherited service is backed by an in-memory [FakeBleTransport] so a
/// host test that reaches an inherited BLE path (for example
/// `isD3200ConnectedToSystem`) never touches the production method channel.
class FakeBleServiceBase extends BleService {
  FakeBleServiceBase({this.connectedFlag = true})
    : super(
        transport: FakeBleTransport(
          initialAdapterState: BluetoothAdapterState.on,
        ),
      );

  final packetController = StreamController<DecodedPacket>.broadcast();
  final connectionController = StreamController<bool>.broadcast();

  bool connectedFlag;

  @override
  Stream<DecodedPacket> get packets => packetController.stream;

  @override
  Stream<bool> get connectionState => connectionController.stream;

  @override
  bool get isConnected => connectedFlag;

  void emitConnection(bool up) {
    connectedFlag = up;
    connectionController.add(up);
  }
}
