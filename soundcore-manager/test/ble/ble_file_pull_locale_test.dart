// BleFilePull failures: typed BleError messages follow the active locale,
// internal incomplete diagnostics stay English, and snapshots keep their
// original language after a locale switch.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

late AppTestRoot _root;

OfflineFileEntry _file(int fileId, int frames) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: frames * 20);

DecodedPacket _packet(int commandId, Uint8List raw) => DecodedPacket(
  raw: raw,
  statusByte: 1,
  cmdType: RxCmd.transportType,
  cmdId: commandId,
  payload: Uint8List(0),
);

DecodedPacket _shortHead10() => _packet(RxCmd.fileHeadId, Uint8List(10));

DecodedPacket _done10() => _packet(RxCmd.fileDoneId, Uint8List(10));

DecodedPacket _shortHeadFor(int fileId) {
  final raw = Uint8List(17);
  raw.setRange(9, 13, u32Le(fileId));
  return _packet(RxCmd.fileHeadId, raw);
}

DecodedPacket _keyedHead97(int fileId) {
  final raw = Uint8List(97);
  raw.setRange(9, 13, u32Le(fileId));
  raw.setRange(13, 17, u32Le(0));
  for (var i = 0; i < 16; i++) {
    raw[17 + i] = 0x11 + i; // nonce (16 B)
  }
  for (var i = 0; i < 46; i++) {
    raw[33 + i] = 0x30 + i; // encryptedFileKey (46 B)
  }
  for (var i = 0; i < 16; i++) {
    raw[79 + i] = 0x50 + i; // sessionNonce (16 B)
  }
  return _packet(RxCmd.fileHeadId, raw);
}

Uint8List _sliceFrame(int seq, Uint8List payload) {
  final raw = Uint8List(175);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, payload);
  return raw;
}

DecodedPacket _badMarkerSlice(int seq) => _packet(
  RxCmd.fileSliceId,
  _sliceFrame(seq, Uint8List(160)..fillRange(0, 160, 0x42)),
);

DecodedPacket _partialSlice(int seq) => _packet(
  RxCmd.fileSliceId,
  _sliceFrame(seq, Uint8List(160)..fillRange(0, 160, 0xbc)),
);

class _FakePull {
  _FakePull(this._script) {
    pull = BleFilePull(
      packets: _packets.stream,
      write: _onWrite,
      crypto: DeviceCrypto(),
    );
  }

  final List<DecodedPacket> Function(int requestedFileId) _script;
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>();
  late final BleFilePull pull;

  Future<void> _onWrite(List<int> frame) async {
    final raw = Uint8List.fromList(frame);
    if (raw.length <= 8 ||
        raw[5] != RxCmd.transportType ||
        raw[6] != RxCmd.fileHeadId) {
      return;
    }
    for (final packet in _script(readU32Le(raw, 13))) {
      if (!_packets.isClosed) _packets.add(packet);
    }
  }

  Future<void> close() => _packets.close();
}

Future<Object?> _errorOf(Future<String> future) async {
  try {
    await future.timeout(const Duration(seconds: 10));
  } catch (error) {
    return error;
  }
  fail('expected the pull to fail');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('ble_file_pull_locale_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh pull failures keep the legacy BleError copy', () async {
    final unexpected = _FakePull(
      (_) => [_shortHeadFor(999), _done10()],
    );
    addTearDown(unexpected.close);
    final unexpectedError = await _errorOf(
      unexpected.pull.pullFile(_file(4001, 1)),
    );
    expect(
      unexpectedError,
      isA<BleError>()
          .having((e) => e.kind, 'kind', BleFailureKind.unexpectedFile)
          .having(
            (e) => e.message,
            'message',
            '设备返回了其他文件 (999) 的数据，而不是 4001。请在录音结束后重试。',
          ),
    );
    expect(
      (unexpectedError as BleError).message,
      zh.bleErrorUnexpectedFile(999, 4001),
    );

    final badMarker = _FakePull(
      (_) => [_shortHead10(), _badMarkerSlice(0), _done10()],
    );
    addTearDown(badMarker.close);
    final markerError = await _errorOf(
      badMarker.pull.pullFile(_file(4002, 1)),
    );
    expect(
      markerError,
      isA<BleError>()
          .having((e) => e.kind, 'kind', BleFailureKind.plaintextFrameInvalid)
          .having(
            (e) => e.message,
            'message',
            '设备返回了未加密的数据，但切片 0 不是明文音频帧，已放弃本次下载。',
          ),
    );

    final undecryptable = _FakePull(
      (id) => [_keyedHead97(id), _done10()],
    );
    addTearDown(undecryptable.close);
    final decryptError = await _errorOf(
      undecryptable.pull.pullFile(_file(4003, 1)),
    );
    expect(
      decryptError,
      isA<BleError>()
          .having((e) => e.kind, 'kind', BleFailureKind.decryptUnavailable)
          .having(
            (e) => e.message,
            'message',
            '无法解密文件 4003 的数据（文件密钥不可用），已放弃本次下载。',
          ),
    );
  });

  test('en pull failures use generated copy without CJK', () async {
    AppL10n.apply(const Locale('en'));
    final unexpected = _FakePull(
      (_) => [_shortHeadFor(999), _done10()],
    );
    addTearDown(unexpected.close);
    final unexpectedError = await _errorOf(
      unexpected.pull.pullFile(_file(4004, 1)),
    );
    expect(
      unexpectedError,
      isA<BleError>().having(
        (e) => e.message,
        'message',
        en.bleErrorUnexpectedFile(999, 4004),
      ),
    );
    expect((unexpectedError as BleError).message, isNot(zh.bleErrorUnexpectedFile(999, 4004)));
    expect(_cjk.hasMatch(unexpectedError.message), isFalse);

    final badMarker = _FakePull(
      (_) => [_shortHead10(), _badMarkerSlice(0), _done10()],
    );
    addTearDown(badMarker.close);
    final markerError = await _errorOf(
      badMarker.pull.pullFile(_file(4005, 1)),
    );
    expect(
      markerError,
      isA<BleError>().having(
        (e) => e.message,
        'message',
        en.bleErrorPlaintextFrameInvalid(0),
      ),
    );
    expect((markerError as BleError).message, contains('slice 0'));
    expect(_cjk.hasMatch(markerError.message), isFalse);

    final undecryptable = _FakePull(
      (id) => [_keyedHead97(id), _done10()],
    );
    addTearDown(undecryptable.close);
    final decryptError = await _errorOf(
      undecryptable.pull.pullFile(_file(4006, 1)),
    );
    expect(
      decryptError,
      isA<BleError>().having(
        (e) => e.message,
        'message',
        en.bleErrorDecryptUnavailable(4006),
      ),
    );
    expect((decryptError as BleError).message, contains('file 4006'));
    expect(_cjk.hasMatch(decryptError.message), isFalse);
  });

  test('a captured error keeps its language after a locale switch', () async {
    final badMarker = _FakePull(
      (_) => [_shortHead10(), _badMarkerSlice(0), _done10()],
    );
    addTearDown(badMarker.close);
    final zhError = await _errorOf(badMarker.pull.pullFile(_file(4007, 1)));
    expect(
      (zhError as BleError).message,
      zh.bleErrorPlaintextFrameInvalid(0),
    );

    AppL10n.apply(const Locale('en'));
    expect(zhError.message, zh.bleErrorPlaintextFrameInvalid(0));
    expect(zhError.message, isNot(en.bleErrorPlaintextFrameInvalid(0)));
    final enPull = _FakePull(
      (_) => [_shortHead10(), _badMarkerSlice(0), _done10()],
    );
    addTearDown(enPull.close);
    final enError = await _errorOf(enPull.pull.pullFile(_file(4008, 1)));
    expect(
      (enError as BleError).message,
      en.bleErrorPlaintextFrameInvalid(0),
    );
  });

  test('internal incomplete diagnostics stay English in both locales',
      () async {
    Future<StateError> incomplete() async {
      final fake = _FakePull(
        (_) => [_shortHead10(), _partialSlice(0), _done10()],
      );
      addTearDown(fake.close);
      final error = await _errorOf(fake.pull.pullFile(_file(4009, 2)));
      expect(error, isA<StateError>());
      expect(error, isNot(isA<BleError>()));
      return error! as StateError;
    }

    final zhError = await incomplete();
    expect(zhError.message, contains('Incomplete BLE export:'));
    AppL10n.apply(const Locale('en'));
    final enError = await incomplete();
    expect(enError.message, contains('Incomplete BLE export:'));
    expect(enError.message, isNot(contains('下载')));
  });
}
