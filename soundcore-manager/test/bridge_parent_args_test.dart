import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pure-function test for the helper argv contract.
///
/// Nothing here starts a process, touches the bundled helper or 17890: the
/// only thing under test is the eight-element list handed to `Process.start`.
void main() {
  const profileFile =
      '/Users/x/Library/Application Support/AnkerRecorder/audio_profile.json';

  List<String> build({
    String profileId = 'shirt',
    String profileFile_ = profileFile,
    int parentPid = 4242,
    String host = '127.0.0.1',
    int port = 17890,
  }) => buildBridgeHelperArgs(
    profileId: profileId,
    profileFile: profileFile_,
    parentPid: parentPid,
    host: host,
    port: port,
  );

  List<String> buildWithMonitorFlag({required bool monitorIdleSleep}) =>
      Function.apply(
            buildBridgeHelperArgs,
            const <Object?>[],
            <Symbol, Object?>{
              #profileId: 'shirt',
              #profileFile: profileFile,
              #parentPid: 4242,
              #monitorIdleSleep: monitorIdleSleep,
            },
          )
          as List<String>;

  group('buildBridgeHelperArgs', () {
    test('default argv is the fixed eight-element contract, in order', () {
      expect(build(), <String>[
        '--tcp',
        '127.0.0.1:17890',
        '--profile',
        'shirt',
        '--profile-file',
        profileFile,
        '--parent-pid',
        '4242',
      ]);
      expect(build(), hasLength(8));
    });

    test('flags sit at the frozen even indexes 0/2/4/6', () {
      final args = build();
      expect(args[0], '--tcp');
      expect(args[2], '--profile');
      expect(args[4], '--profile-file');
      expect(args[6], '--parent-pid');
    });

    test('host and port override only the tcp endpoint', () {
      final args = build(host: '10.0.0.5', port: 1234);
      expect(args, hasLength(8));
      expect(args[1], '10.0.0.5:1234');
      expect(args[0], '--tcp');
      expect(args[2], '--profile');
      expect(args[7], '4242');
    });

    test('a profile path with spaces stays one verbatim argument', () {
      final args = build(profileFile_: profileFile);
      expect(args, hasLength(8));
      expect(args[5], profileFile);
      expect(args[5], contains(' '));
      // Process.start does not use a shell, so no element may be quoted or
      // escaped; quoting would show up as literal characters in the argv.
      for (final argument in args) {
        expect(argument, isNot(contains('"')), reason: 'quoted: $argument');
        expect(argument, isNot(contains(r'\')), reason: 'escaped: $argument');
      }
    });

    test('profile id and parent pid are passed as separate elements', () {
      final args = build(profileId: 'close', parentPid: 99999);
      expect(args[3], 'close');
      expect(args[4], '--profile-file');
      expect(args[7], '99999');
      expect(args, isNot(contains('close 99999')));
    });

    test('a single-digit parent pid is still its own element', () {
      expect(build(parentPid: 1)[7], '1');
      expect(build(parentPid: 1), hasLength(8));
    });

    test('the default argv never contains the idle-sleep flag', () {
      expect(build(), isNot(contains('--monitor-idle-sleep')));
    });

    test('monitorIdleSleep appends the flag as the ninth element', () {
      final args = buildWithMonitorFlag(monitorIdleSleep: true);
      expect(args, hasLength(9));
      expect(args[8], '--monitor-idle-sleep');
      expect(args.sublist(0, 8), build());
    });

    test('monitorIdleSleep false keeps the eight-element contract', () {
      final args = buildWithMonitorFlag(monitorIdleSleep: false);
      expect(args, hasLength(8));
      expect(args, build());
      expect(args, isNot(contains('--monitor-idle-sleep')));
    });
  });
}
