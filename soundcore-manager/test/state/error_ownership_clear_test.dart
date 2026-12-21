// Error-ownership clearing: explicit WAV export and foreground WAV
// preparation clear only the failure they themselves published, while an
// unrelated error and the legacy plain-text fallback keep their established
// behavior.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;

class _HandshakeBle extends FakeBleServiceBase {
  _HandshakeBle() : super(connectedFlag: true);

  Completer<void>? writeGate;
  Object? writeError;
  int writes = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes++;
    final gate = writeGate;
    if (gate != null) await gate.future;
    final error = writeError;
    if (error != null) throw error;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('error_ownership_clear_');
  });

  setUp(() async {
    AppL10n.apply(const Locale('zh'));
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
    await _root.exportsDir.create(recursive: true);
  });

  tearDown(() {
    AppL10n.apply(const Locale('zh'));
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  File writeOpus(int fileId, {int frames = 2}) => File(_root.exportPath(fileId))
    ..writeAsBytesSync(opusPayload(frames));

  test('exportLocalAsWav clears only its own failure after a successful retry',
      () async {
    const id = 1783930001;
    final opus = writeOpus(id);
    final wavPath = p.join(_root.exportsDir.path, '$id.wav');
    var fail = true;
    final c = RecorderController(
      loadPersistedState: false,
      wavConverter: (path) async {
        if (fail) throw StateError('bad opus');
        File(wavPath).writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
        return wavPath;
      },
    );
    addTearDown(c.dispose);

    await expectLater(
      c.exportLocalAsWav(opus.path),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          zh.errorExportWavFailed,
        ),
      ),
    );
    expect(c.errorMessage, zh.errorExportWavFailed);

    fail = false;
    final produced = await c.exportLocalAsWav(opus.path);
    expect(produced, wavPath);
    expect(File(wavPath).existsSync(), isTrue);
    expect(
      c.errorMessage,
      isNull,
      reason: 'the success path may clear only the failure it owns',
    );

    c.errorMessage = 'other-error';
    final again = await c.exportLocalAsWav(opus.path);
    expect(again, wavPath);
    expect(c.errorMessage, 'other-error');

    c.errorMessage = zh.errorExportWavFailed;
    await c.exportLocalAsWav(opus.path);
    expect(c.errorMessage, isNull);
  });

  test('WAV conversion clears only its own preparation failure', () async {
    const id = 1783930002;
    final opus = writeOpus(id);
    final wavPath = p.join(_root.exportsDir.path, '$id.wav');
    var fail = true;
    final c = RecorderController(
      loadPersistedState: false,
      wavConverter: (path) async {
        if (fail) throw StateError('bad opus');
        File(wavPath).writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
        return wavPath;
      },
    );
    addTearDown(c.dispose);

    final failed = await c.debugConvertExportToWav(opus.path, register: true);
    expect(failed, opus.path);
    expect(c.errorMessage, zh.errorPreparePlaybackFailed);

    fail = false;
    final produced = await c.debugConvertExportToWav(opus.path, register: true);
    expect(produced, wavPath);
    expect(
      c.errorMessage,
      isNull,
      reason: 'a successful conversion clears only its own retry message',
    );

    c.errorMessage = 'other-error';
    await c.debugConvertExportToWav(opus.path, register: true);
    expect(c.errorMessage, 'other-error');

    c.errorMessage = zh.errorPreparePlaybackFailed;
    await c.debugConvertExportToWav(opus.path, register: true);
    expect(c.errorMessage, isNull);
  });

  test('owned failures render in the active locale when they occur', () async {
    AppL10n.apply(const Locale('en'));
    const id = 1783930003;
    final opus = writeOpus(id);
    final wavPath = p.join(_root.exportsDir.path, '$id.wav');
    var fail = true;
    final c = RecorderController(
      loadPersistedState: false,
      wavConverter: (path) async {
        if (fail) throw StateError('bad opus');
        File(wavPath).writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
        return wavPath;
      },
    );
    addTearDown(c.dispose);

    await expectLater(
      c.exportLocalAsWav(opus.path),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          en.errorExportWavFailed,
        ),
      ),
    );
    expect(c.errorMessage, en.errorExportWavFailed);
    expect(c.errorMessage, isNot(zh.errorExportWavFailed));

    fail = false;
    final produced = await c.exportLocalAsWav(opus.path);
    expect(produced, wavPath);
    expect(c.errorMessage, isNull);

    fail = true;
    await c.debugConvertExportToWav(opus.path, register: true);
    expect(c.errorMessage, en.errorPreparePlaybackFailed);
    expect(c.errorMessage, isNot(zh.errorPreparePlaybackFailed));
  });

  test('handshake failure clears its own preparing-device status', () async {
    final ble = _HandshakeBle()..writeError = StateError('boom');
    final c = RecorderController(loadPersistedState: false, ble: ble)
      ..connected = true
      ..phase = AppPhase.ready
      ..encryptReady = false;
    addTearDown(c.dispose);

    final ok = await c
        .establishEncryptSession()
        .timeout(const Duration(seconds: 2));
    expect(ok, isFalse);
    expect(c.encryptReady, isFalse);
    expect(c.errorMessage, isNotNull);
    expect(c.statusMessage, isNull);
    expect(c.statusKind, isNull);
  });

  test('handshake failure keeps a newer status assigned while pending',
      () async {
    final gate = Completer<void>();
    final ble = _HandshakeBle()
      ..writeGate = gate
      ..writeError = StateError('boom');
    final c = RecorderController(loadPersistedState: false, ble: ble)
      ..connected = true
      ..phase = AppPhase.ready
      ..encryptReady = false;
    addTearDown(c.dispose);

    final handshake = c.establishEncryptSession();
    await _until(() => ble.writes == 1, reason: 'the encrypt key write');
    expect(c.statusMessage, zh.statusPreparingDevice);
    expect(c.statusKind, StatusKind.preparingDevice);

    c.statusMessage = 'newer-status';
    gate.complete();
    final ok = await handshake.timeout(const Duration(seconds: 2));
    expect(ok, isFalse);
    expect(c.statusMessage, 'newer-status');
    expect(c.statusMessage, isNot(zh.statusPreparingDevice));
    expect(c.statusKind, isNull);
  });
}

Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}
