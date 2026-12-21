// Realtime BLE stream messages localize in zh (legacy bytes) and en
// (generated catalog, no CJK) across receive progress, start/finalize
// outcomes, rejection, supersede and incomplete takes, while messageKey and
// captured snapshots stay stable across locale switches.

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

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');
late AppTestRoot _root;

Future<void> _reset() async {
  for (final entity in [_root.exportsDir, _root.fileKeysFile]) {
    if (await entity.exists()) await entity.delete(recursive: true);
  }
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

Future<void> _pump() => pumpEventQueue(times: 30);

DecodedPacket _rx(int cmdType, int cmdId, List<int> payload) {
  final length = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    cmdType, cmdId, length & 0xFF, length >> 8,
    ...payload,
  ];
  return DecodedPacket.fromBytes([...body, ProtocolFrame.checksum(body)]);
}

DecodedPacket _plaintextSlice(int seq, {int fill = 0x11}) {
  final payload = <int>[
    ...u32Le(seq),
    0, // flags
    0xbc,
    ...List<int>.filled(159, fill),
  ];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

DecodedPacket _refusedHead() =>
    _rx(RxCmd.transportType, RxCmd.fileHeadId, const [0xFF]);

RealtimeBleStream _stream(
  StreamController<DecodedPacket> packets, {
  Future<void> Function(List<int>)? write,
}) => RealtimeBleStream(
  packets: packets.stream,
  write: write ?? (_) async {},
  crypto: DeviceCrypto(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('realtime_messages_locale_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AppL10n.apply(const Locale('zh'));
    await _reset();
  });

  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('realtime ARB snapshots keep zh legacy copy and en has no CJK', () {
    expect(zh.realtimeReceiving('1.5'), '实时接收 1.5 KB');
    expect(zh.realtimeTransferring, '实时传输中…');
    expect(zh.realtimeStartFailed, '实时传输启动失败');
    expect(zh.realtimeRequestRejected, '设备拒绝了实时传输请求');
    expect(zh.realtimeFileIncomplete, '实时文件不完整');
    expect(zh.realtimeTakeSuperseded, '实时文件已被新录音接替');
    expect(zh.realtimeReceivePaused, '已暂停接收');
    expect(zh.realtimeFileSaved, '实时文件已保存');
    expect(zh.realtimeQuarantineFailed('/tmp/1.opus'), '无法隔离旧录音文件 /tmp/1.opus');
    expect(zh.realtimeQuarantineTargetExists, '隔离目标已存在');

    final enValues = <String>[
      en.realtimeReceiving('1.5'),
      en.realtimeTransferring,
      en.realtimeStartFailed,
      en.realtimeRequestRejected,
      en.realtimeFileIncomplete,
      en.realtimeTakeSuperseded,
      en.realtimeReceivePaused,
      en.realtimeFileSaved,
      en.realtimeQuarantineFailed('/tmp/1.opus'),
      en.realtimeQuarantineTargetExists,
    ];
    final zhValues = <String>[
      zh.realtimeReceiving('1.5'),
      zh.realtimeTransferring,
      zh.realtimeStartFailed,
      zh.realtimeRequestRejected,
      zh.realtimeFileIncomplete,
      zh.realtimeTakeSuperseded,
      zh.realtimeReceivePaused,
      zh.realtimeFileSaved,
      zh.realtimeQuarantineFailed('/tmp/1.5.opus'),
      zh.realtimeQuarantineTargetExists,
    ];
    for (var i = 0; i < enValues.length; i++) {
      expect(_cjk.hasMatch(enValues[i]), isFalse, reason: enValues[i]);
      expect(enValues[i], isNot(zhValues[i]));
    }
    expect(en.realtimeReceiving('1.5'), contains('1.5'));
    expect(en.realtimeQuarantineFailed('/tmp/1.opus'), contains('/tmp/1.opus'));
    expect(zh.realtimeReceiving('1.5'), zhValues.first);

    final enNonProgress = RealtimeStreamState(
      message: en.realtimeFileSaved,
    );
    expect(enNonProgress.messageKey, en.realtimeFileSaved);
    expect(
      enNonProgress.messageKey,
      isNot(RealtimeStreamState.progressMessageKey),
    );
    final enProgress = RealtimeStreamState(
      message: en.realtimeReceiving('1.5'),
      messageKey: RealtimeStreamState.progressMessageKey,
    );
    expect(enProgress.messageKey, RealtimeStreamState.progressMessageKey);
  });

  test('live lifecycle messages localize in zh and en', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final fileId = locale.languageCode == 'zh' ? 1783930001 : 1783930002;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = File(_root.exportPath(fileId));
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);
      await _until(() => stream.state.active, reason: 'live start');
      expect(stream.state.message, l.realtimeTransferring);
      expect(stream.state.messageKey, l.realtimeTransferring);
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(stream.state.message), isFalse);
        expect(stream.state.message, isNot(zh.realtimeTransferring));
      }

      packets.add(_plaintextSlice(0));
      await _until(
        () =>
            stream.state.bytesReceived == 160 &&
            stream.state.message == l.realtimeReceiving('0.2'),
        reason: 'first slice progress',
      );
      expect(stream.state.messageKey, RealtimeStreamState.progressMessageKey);
      if (locale.languageCode == 'en') {
        expect(stream.state.message, 'Receiving live · 0.2 KB');
        expect(_cjk.hasMatch(stream.state.message), isFalse);
      } else {
        expect(stream.state.message, '实时接收 0.2 KB');
      }

      packets.add(_plaintextSlice(1));
      await _until(
        () =>
            stream.state.bytesReceived == 320 &&
            stream.state.message == l.realtimeReceiving('0.3'),
        reason: 'second slice progress',
      );
      expect(stream.state.messageKey, RealtimeStreamState.progressMessageKey);
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(stream.state.message), isFalse);
      }

      await stream.stop();
      expect(stream.state.active, isFalse);
      expect(stream.state.message, l.realtimeFileSaved);
      expect(stream.state.messageKey, l.realtimeFileSaved);
      expect(stream.state.path, isNotNull);
      expect(await file.length(), 320);
      if (locale.languageCode == 'en') {
        expect(stream.state.message, 'Live recording saved');
        expect(_cjk.hasMatch(stream.state.message), isFalse);
      } else {
        expect(stream.state.message, '实时文件已保存');
      }
    }
  });

  test('a captured snapshot and progress key survive a locale switch',
      () async {
    const fileId = 1783930003;
    AppL10n.apply(const Locale('en'));
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = File(_root.exportPath(fileId));
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160, reason: 'first slice');
    final captured = stream.state;
    expect(captured.message, en.realtimeReceiving('0.2'));
    expect(captured.messageKey, RealtimeStreamState.progressMessageKey);

    AppL10n.apply(const Locale('zh'));
    await _pump();
    expect(stream.state.message, en.realtimeReceiving('0.2'));
    expect(captured.message, en.realtimeReceiving('0.2'));
    expect(captured.messageKey, RealtimeStreamState.progressMessageKey);
    expect(_cjk.hasMatch(stream.state.message), isFalse);

    packets.add(_plaintextSlice(1));
    await _until(
      () =>
          stream.state.bytesReceived == 320 &&
          stream.state.message == zh.realtimeReceiving('0.3'),
      reason: 'progress follows the new locale',
    );
    expect(stream.state.messageKey, RealtimeStreamState.progressMessageKey);

    await stream.stop();
    expect(stream.state.message, zh.realtimeFileSaved);
    expect(stream.state.messageKey, zh.realtimeFileSaved);
    expect(captured.message, en.realtimeReceiving('0.2'));
  });

  test('rejection final message localizes in zh and en', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final fileId = locale.languageCode == 'zh' ? 1783930004 : 1783930005;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = File(_root.exportPath(fileId));
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);
      packets.add(_refusedHead());
      await _until(
        () =>
            !stream.state.active && stream.state.finalizeReason == 'rejected',
        reason: 'rejected final state',
      );
      expect(stream.state.message, l.realtimeRequestRejected);
      expect(stream.state.messageKey, l.realtimeRequestRejected);
      expect(await file.exists(), isFalse);
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(stream.state.message), isFalse);
        expect(stream.state.message, isNot(zh.realtimeRequestRejected));
      }
    }
  });

  test('start failure final message localizes in zh and en', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final fileId = locale.languageCode == 'zh' ? 1783930006 : 1783930007;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(
        packets,
        write: (_) async => throw StateError('write refused'),
      );
      final file = File(_root.exportPath(fileId));
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await expectLater(
        stream.startForFile(fileId),
        throwsA(isA<StateError>()),
      );
      expect(stream.state.active, isFalse);
      expect(stream.state.finalizeReason, 'start_failed');
      expect(stream.state.message, l.realtimeStartFailed);
      expect(stream.state.messageKey, l.realtimeStartFailed);
      expect(await file.exists(), isFalse);
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(stream.state.message), isFalse);
        expect(stream.state.message, isNot(zh.realtimeStartFailed));
      }
    }
  });

  test('incomplete final message localizes in zh and en', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final fileId = locale.languageCode == 'zh' ? 1783930008 : 1783930009;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = File(_root.exportPath(fileId));
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: locale.languageCode == 'zh' ? 7001 : 7002,
      );
      // A fresh take whose first slice is not sequence 0 is suspect.
      packets.add(_plaintextSlice(1));
      await _until(() => stream.state.bytesReceived == 160, reason: 'slice');
      await stream.stop();
      expect(stream.state.path, isNull);
      expect(stream.state.integritySuspect, isTrue);
      expect(stream.state.message, l.realtimeFileIncomplete);
      expect(stream.state.messageKey, l.realtimeFileIncomplete);
      expect(await file.exists(), isFalse);
      expect(await File('${file.path}.incomplete').exists(), isTrue);
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(stream.state.message), isFalse);
        expect(stream.state.message, isNot(zh.realtimeFileIncomplete));
      }
    }
  });

  test('superseded final message localizes in zh and en', () async {
    for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
      AppL10n.apply(locale);
      final l = lookupAppLocalizations(locale);
      final fileId = locale.languageCode == 'zh' ? 1783930010 : 1783930011;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = File(_root.exportPath(fileId));
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });
      final firstToken = locale.languageCode == 'zh' ? 7101 : 7102;
      final secondToken = firstToken + 1;

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: firstToken,
      );
      packets.add(_plaintextSlice(0));
      await _until(() => stream.state.bytesReceived == 160, reason: 'slice');
      final superseded = stream.stateStream.firstWhere(
        (state) =>
            state.finalizeReason ==
            RealtimeStreamState.takeSupersededFinalizeReason,
      );
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: secondToken,
      );
      final oldFinal = await superseded.timeout(const Duration(seconds: 5));
      expect(oldFinal.path, isNull);
      expect(oldFinal.message, l.realtimeTakeSuperseded);
      expect(oldFinal.messageKey, l.realtimeTakeSuperseded);
      expect(oldFinal.bytesReceived, 160);
      expect(stream.state.active, isTrue);
      expect(stream.state.takeToken, secondToken);
      if (locale.languageCode == 'en') {
        expect(_cjk.hasMatch(oldFinal.message), isFalse);
        expect(oldFinal.message, isNot(zh.realtimeTakeSuperseded));
      }
      await stream.stop();
    }
  });
}
