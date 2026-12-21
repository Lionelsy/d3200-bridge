// `RealtimeStreamState.messageKey` is the structured identity of a live
// progress message: explicit producers win, the legacy Chinese prefix still
// maps to `realtime-progress`, and every other message keeps its own text.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('realtime_message_key_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() {
    AppL10n.apply(const Locale('zh'));
  });

  tearDown(() {
    AppL10n.apply(const Locale('zh'));
  });

  test('legacy progress messages map to the shared progress key', () {
    const first = RealtimeStreamState(
      active: true,
      fileId: 7,
      message: '实时接收 1.5 KB',
      bytesReceived: 1536,
    );
    const second = RealtimeStreamState(
      active: true,
      fileId: 7,
      message: '实时接收 2.0 KB',
      bytesReceived: 2048,
    );
    expect(first.messageKey, RealtimeStreamState.progressMessageKey);
    expect(second.messageKey, RealtimeStreamState.progressMessageKey);
    expect(first.messageKey, 'realtime-progress');
    expect(first.messageKey, second.messageKey);
    expect(first.message, isNot(second.message));
  });

  test('non-progress and localized messages keep their own key', () {
    for (final message in <String>[
      '',
      '准备接收',
      '实时接收完成',
      'Receiving 1.5 KB',
      'Live receive 1.5 KB',
      '正在接收 1.5 KB',
    ]) {
      expect(
        RealtimeStreamState(message: message).messageKey,
        message,
        reason: '"$message"',
      );
    }
  });

  test('an explicit constructor override wins over derived behavior', () {
    const progress = RealtimeStreamState(
      message: '实时接收 1.5 KB',
      messageKey: 'custom-progress',
    );
    expect(progress.messageKey, 'custom-progress');

    const localized = RealtimeStreamState(
      message: 'Receiving 1.5 KB',
      messageKey: RealtimeStreamState.progressMessageKey,
    );
    expect(localized.messageKey, RealtimeStreamState.progressMessageKey);
    expect(localized.messageKey, 'realtime-progress');
  });

  test('copyWith preserves, overrides and clears the explicit key', () {
    const base = RealtimeStreamState(
      active: true,
      message: 'Receiving 1.5 KB',
      messageKey: 'realtime-progress',
    );

    final preserved = base.copyWith(bytesReceived: 4096);
    expect(preserved.messageKey, 'realtime-progress');
    expect(preserved.message, base.message);
    expect(preserved.bytesReceived, 4096);

    final overridden = base.copyWith(messageKey: 'verify');
    expect(overridden.messageKey, 'verify');
    expect(overridden.message, base.message);

    final cleared = base.copyWith(clearMessageKey: true);
    expect(
      cleared.messageKey,
      base.message,
      reason: 'clearing the override falls back to a non-progress message key',
    );

    const legacy = RealtimeStreamState(message: '实时接收 1.0 KB');
    final clearedLegacy = legacy.copyWith(clearMessageKey: true);
    expect(
      clearedLegacy.messageKey,
      RealtimeStreamState.progressMessageKey,
      reason: 'clearing an override still derives the legacy prefix key',
    );

    final clearedWithNewKey = base.copyWith(
      messageKey: 'ignored',
      clearMessageKey: true,
    );
    expect(clearedWithNewKey.messageKey, base.message);
  });

  test('copyWith with a new message derives the key when no override exists',
      () {
    const plain = RealtimeStreamState(message: '准备接收');
    expect(plain.copyWith(message: '实时接收 2.0 KB').messageKey,
        RealtimeStreamState.progressMessageKey);
    expect(
      plain.copyWith(message: 'Receiving 2.0 KB').messageKey,
      'Receiving 2.0 KB',
    );
    expect(plain.copyWith(message: '准备接收').messageKey, '准备接收');
  });

  test('localized English progress keeps the shared key', () {
    final en = lookupAppLocalizations(const Locale('en'));
    final zh = lookupAppLocalizations(const Locale('zh'));
    final first = RealtimeStreamState(
      active: true,
      fileId: 9,
      bytesReceived: 1536,
      message: en.realtimeReceiving('1.5'),
      messageKey: RealtimeStreamState.progressMessageKey,
    );
    final second = RealtimeStreamState(
      active: true,
      fileId: 9,
      bytesReceived: 2048,
      message: en.realtimeReceiving('2.0'),
      messageKey: RealtimeStreamState.progressMessageKey,
    );

    expect(first.message, en.realtimeReceiving('1.5'));
    expect(first.message, isNot(contains('实时')));
    expect(first.message, isNot(contains('接收')));
    expect(first.messageKey, RealtimeStreamState.progressMessageKey);
    expect(second.messageKey, first.messageKey);
    expect(first.message, isNot(second.message));

    for (final message in <String>[
      en.realtimeTransferring,
      en.realtimeReceivePaused,
      en.realtimeFileSaved,
      zh.realtimeTransferring,
    ]) {
      expect(
        RealtimeStreamState(message: message).messageKey,
        message,
        reason: '"$message"',
      );
    }
  });

  test('real stream progress under English uses the structured key', () async {
    AppL10n.apply(const Locale('en'));
    final en = lookupAppLocalizations(const Locale('en'));
    String receiving(int bytes) =>
        en.realtimeReceiving((bytes / 1024).toStringAsFixed(1));

    const fileId = 1700010001;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    final file = File(_root.exportPath(fileId));
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    await _until(() => stream.state.active, reason: 'the live session');

    packets.add(_plaintextSlice(0));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the first slice is processed',
    );
    expect(stream.state.message, receiving(160));
    expect(stream.state.message, isNot(contains('实时')));
    expect(stream.state.messageKey, RealtimeStreamState.progressMessageKey);

    packets.add(_plaintextSlice(1));
    await _until(
      () => stream.state.bytesReceived == 320,
      reason: 'the second slice is processed',
    );
    expect(stream.state.message, receiving(320));
    expect(stream.state.messageKey, RealtimeStreamState.progressMessageKey);
    expect(
      stream.state.messageKey,
      RealtimeStreamState.progressMessageKey,
      reason: 'the localized progress text changed while the key stayed put',
    );
  });
}

/// Builds an RX frame whose status byte reads success.
DecodedPacket _rx(int cmdType, int cmdId, List<int> payload) {
  final length = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    cmdType, cmdId, length & 0xFF, length >> 8,
    ...payload,
  ];
  return DecodedPacket.fromBytes([...body, ProtocolFrame.checksum(body)]);
}

/// One plaintext 160-B Opus slice (TOC 0xbc, so no file key is needed).
DecodedPacket _plaintextSlice(int seq) {
  final payload = <int>[
    ...u32Le(seq),
    0, // flags
    0xbc,
    ...List<int>.filled(159, 0x11),
  ];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

Future<void> _until(
  bool Function() predicate, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
