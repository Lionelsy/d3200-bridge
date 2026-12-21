// Catalog contract for controller/service messages: stable keys, placeholder
// arguments, value equality, semantic status kinds and locale rendering.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('status messages expose stable ARB keys and semantic kinds', () {
    final cases = <(UserMessage, String, StatusKind?)>[
      (M.preparingDevice, 'statusPreparingDevice', StatusKind.preparingDevice),
      (M.playing, 'statusPlaying', StatusKind.playing),
      (M.playingAt('60.0'), 'statusPlayingAt', StatusKind.playing),
      (M.preparingPlayback, 'statusPreparingPlayback', StatusKind.preparingPlayback),
      (M.listingFiles, 'statusListingFiles', StatusKind.listingFiles),
      (M.recording, 'statusRecording', StatusKind.recording),
      (M.recordingFile(42), 'statusRecordingFile', StatusKind.recording),
      (M.saved, 'statusSaved', null),
      (M.appExiting, 'statusAppExiting', null),
      (M.exportCancelled, 'statusExportCancelled', null),
      (M.connecting, 'menuStateConnecting', null),
      (M.connected, 'menuStateConnected', null),
      (M.notConnected, 'menuStateDisconnected', null),
      (M.startingRecording, 'statusStartingRecording', null),
      (M.gettingDeviceInfo, 'statusGettingDeviceInfo', null),
      (M.syncingClock, 'statusSyncingClock', null),
      (M.pausingRecording, 'statusPausingRecording', null),
      (M.resumingRecording, 'statusResumingRecording', null),
      (M.stoppingRecording, 'statusStoppingRecording', null),
      (M.binding, 'statusBinding', null),
      (M.unbinding, 'statusUnbinding', null),
      (M.factoryReset, 'statusFactoryReset', null),
      (M.enablingFindMy, 'statusEnablingFindMy', null),
      (M.disablingFindMy, 'statusDisablingFindMy', null),
    ];
    for (final (message, key, kind) in cases) {
      expect(message.key, key);
      expect(message.statusKind, kind, reason: key);
      expect(message.kind, kind, reason: '$key kind is the statusKind alias');
      expect(message.includesAction, isFalse, reason: key);
      expect(message.text(zh), isNotEmpty, reason: key);
      expect(message.text(en), isNotEmpty, reason: key);
    }
  });

  test('parameterized messages carry typed arguments and render them', () {
    final playing = M.playingAt('12.5');
    expect(playing.args, {'sec': '12.5'});
    expect(playing.text(zh), zh.statusPlayingAt('12.5'));
    expect(playing.text(en), en.statusPlayingAt('12.5'));
    expect(playing.text(en), contains('12.5'));

    final file = M.recordingFile(1783917051);
    expect(file.args, {'fileId': 1783917051});
    expect(file.text(zh), zh.statusRecordingFile(1783917051));
    expect(file.text(en), en.statusRecordingFile(1783917051));
    expect(file.text(en), contains('1783917051'));

    final failed = M.saveFailed('disk full');
    expect(failed.args, {'error': 'disk full'});
    expect(failed.text(zh), zh.errorSaveFailed('disk full'));
    expect(failed.text(en), en.errorSaveFailed('disk full'));
  });

  test('error messages declare whether they already include an action', () {
    final errors = <UserMessage>[
      M.exportWavFailed,
      M.preparePlaybackFailed,
      M.deviceNoResponse,
    ];
    for (final message in errors) {
      expect(message.includesAction, isTrue, reason: message.key);
      expect(message.statusKind, isNull, reason: message.key);
      expect(message.text(zh), isNotEmpty);
      expect(message.text(en), isNotEmpty);
    }
    expect(M.exportWavFailed.key, 'errorExportWavFailed');
    expect(M.preparePlaybackFailed.key, 'errorPreparePlaybackFailed');
    expect(M.deviceNoResponse.key, 'errorDeviceNoResponse');
    expect(M.saveFailed('x').includesAction, isFalse);
    expect(M.saveFailed('x').key, 'errorSaveFailed');
  });

  test('value equality compares key and arguments, never the builder', () {
    final a = UserMessage(
      key: 'customKey',
      args: const {'n': 1, 'name': 'x'},
      build: (l, args) => 'A ${args['n']} ${args['name']}',
    );
    final b = UserMessage(
      key: 'customKey',
      args: const {'name': 'x', 'n': 1},
      build: (l, args) => 'B',
    );
    final differentArg = UserMessage(
      key: 'customKey',
      args: const {'n': 2, 'name': 'x'},
      build: (l, args) => 'C',
    );
    final differentKey = UserMessage(
      key: 'otherKey',
      args: const {'n': 1, 'name': 'x'},
      build: (l, args) => 'D',
    );

    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a == differentArg, isFalse);
    expect(a == differentKey, isFalse);
    expect(a.text(zh), 'A 1 x');
    expect(b.text(zh), 'B');

    expect(M.playingAt('5.0'), M.playingAt('5.0'));
    expect(M.playingAt('5.0').hashCode, M.playingAt('5.0').hashCode);
    expect(M.playingAt('5.0'), isNot(M.playingAt('6.0')));
    expect(M.recordingFile(1), M.recordingFile(1));
    expect(M.recordingFile(1), isNot(M.recordingFile(2)));
    expect(M.recording, isNot(M.saved));
    expect(identical(M.recording, M.recording), isTrue);
  });

  test('text and toString follow AppL10n.current', () {
    expect(M.connected.text(zh), zh.menuStateConnected);
    expect(M.connected.text(en), en.menuStateConnected);
    expect(M.connected.text(zh), isNot(M.connected.text(en)));

    expect(M.connected.toString(), zh.menuStateConnected);
    AppL10n.apply(const Locale('en'));
    expect(M.connected.toString(), en.menuStateConnected);
    expect(M.saved.toString(), en.statusSaved);
    expect(M.playingAt('3.0').toString(), en.statusPlayingAt('3.0'));
  });

  test('UserFacingException renders its message in the active locale', () {
    final exception = UserFacingException(M.deviceNoResponse);
    expect(exception.message, M.deviceNoResponse);
    expect(exception.toString(), zh.errorDeviceNoResponse);

    AppL10n.apply(const Locale('en'));
    expect(exception.toString(), en.errorDeviceNoResponse);
    expect(exception.toString(), isNot(zh.errorDeviceNoResponse));
  });
}
