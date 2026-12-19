// Take identity: the pure append/fresh policy and the durable journal.
//
// The controller and the realtime stream both delegate "may I append to this
// export?" to `TakeIdentityPolicy`. These tests pin the decision table and the
// fail-closed journal semantics without Flutter, BLE or a device:
//
//  * a cold process with no journal may never append (`null == null` was the
//    original bug);
//  * only the same App take, on the same device, for the same file id, in a
//    resumable phase may append;
//  * device-key/background boundaries, pre-existing ids, unproven identities
//    and duration/device-clock conflicts always open fresh;
//  * the journal round-trips through a brand-new store instance, recovers from
//    `.bak`, and refuses to guess after corruption/version drift/write failure.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A plausible device RTC file id (whole seconds) at [at].
int _fileIdAt(DateTime at) => at.millisecondsSinceEpoch ~/ 1000;

DateTime _at(int offsetSeconds) =>
    DateTime(2026, 11, 23, 12, 0, 0).add(Duration(seconds: offsetSeconds));

TakeIdentity _identity({
  int token = 1700000000000,
  int? fileId,
  TakeOwner owner = TakeOwner.app,
  TakePhase phase = TakePhase.live,
  DateTime? startedAt,
  DateTime? updatedAt,
  String? deviceSerial = 'DEV-A',
  int? transportDurationMs,
  Set<int> preStartIds = const <int>{},
  String? exactPath,
  bool fileIdWasPreExisting = false,
  bool liveObserved = false,
  bool identityUnproven = false,
}) {
  final start = startedAt ?? _at(0);
  final file = fileId ?? _fileIdAt(start.add(const Duration(seconds: 1)));
  return TakeIdentity(
    token: token,
    fileId: file,
    owner: owner,
    phase: phase,
    startedAt: start,
    updatedAt: updatedAt ?? start.add(const Duration(seconds: 2)),
    deviceSerial: deviceSerial,
    transportDurationMs: transportDurationMs,
    preStartIds: preStartIds,
    exactPath: exactPath,
    fileIdWasPreExisting: fileIdWasPreExisting,
    liveObserved: liveObserved,
    identityUnproven: identityUnproven,
  );
}

TakeOpenFacts _facts({
  required TakeIdentity? identity,
  int? fileId,
  int? callerToken = 1700000000000,
  TakeOwner callerOwner = TakeOwner.app,
  String? deviceSerial = 'DEV-A',
  int? transportDurationMs,
  bool? deviceReportsSameFile,
  bool fileWasPreExisting = false,
  bool terminal = false,
  bool streamHasToken = false,
  int? streamToken,
  bool streamLive = false,
  bool explicitResume = false,
}) {
  final id = fileId ??
      identity?.fileId ??
      _fileIdAt(_at(1));
  return TakeOpenFacts(
    fileId: id,
    callerToken: callerToken,
    callerOwner: callerOwner,
    identity: identity,
    deviceSerial: deviceSerial,
    transportDurationMs: transportDurationMs,
    deviceReportsSameFile: deviceReportsSameFile,
    fileWasPreExisting: fileWasPreExisting,
    terminal: terminal,
    streamHasToken: streamHasToken,
    streamToken: streamToken,
    streamLive: streamLive,
    explicitResume: explicitResume,
  );
}

void main() {
  const policy = TakeIdentityPolicy();

  group('decideTakeOpen — identity gates', () {
    test('no token is never appendable', () {
      final plan = policy.decideTakeOpen(
        _facts(identity: _identity(), callerToken: null),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.token, isNull);
      expect(plan.reason, 'no take token');
      expect(
        plan.identityUnproven,
        isTrue,
        reason: 'a persisted take exists but no caller can prove it',
      );

      final orphan = policy.decideTakeOpen(
        _facts(identity: _identity(), callerToken: 0),
      );
      expect(orphan.mode, TakeOpenMode.fresh);
      expect(orphan.reason, 'no take token');
    });

    test('a terminal boundary opens fresh without calling it unproven', () {
      final plan = policy.decideTakeOpen(
        _facts(identity: _identity(), terminal: true),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.token, 1700000000000);
      expect(plan.reason, 'take already ended');
      expect(plan.identityUnproven, isFalse);
    });

    test('a cold process with no journal can never append (null==null bug)',
        () {
      final plan = policy.decideTakeOpen(
        _facts(identity: null, streamHasToken: false),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'no persisted identity');
      expect(plan.identityUnproven, isFalse);
    });

    test('a pre-existing id without any identity is unproven', () {
      // ③: the journal has nothing for this take, but the id existed before
      // the App start. A fresh open is mandatory *and* the new take may never
      // be used as delete/resume proof.
      final plan = policy.decideTakeOpen(
        _facts(identity: null, fileWasPreExisting: true),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'no persisted identity');
      expect(plan.identityUnproven, isTrue);

      final noToken = policy.decideTakeOpen(
        _facts(
          identity: null,
          callerToken: null,
          fileWasPreExisting: true,
        ),
      );
      expect(noToken.mode, TakeOpenMode.fresh);
      expect(noToken.reason, 'no take token');
      expect(noToken.identityUnproven, isTrue);
    });

    test('same-process live stream identity is enough to append', () {
      // ⑧: a token map entry alone is historical. Only a sink that is still
      // open *and* was opened by this caller token proves the in-process write
      // continues.
      final live = policy.decideTakeOpen(
        _facts(
          identity: null,
          streamHasToken: true,
          streamToken: 1700000000000,
          streamLive: true,
        ),
      );
      expect(live.mode, TakeOpenMode.resume);
      expect(live.reason, 'in-process stream identity');

      final closedSink = policy.decideTakeOpen(
        _facts(
          identity: null,
          streamHasToken: true,
          streamToken: 1700000000000,
        ),
      );
      expect(closedSink.mode, TakeOpenMode.fresh);
      expect(closedSink.reason, 'no persisted identity');
      expect(closedSink.identityUnproven, isTrue);

      // The live sink is direct in-process evidence, so a historical
      // `identityUnproven` flag does not turn a continuing write into a fresh
      // open. Deletion/resume after a real stop is still gated separately.
      final unprovenLive = policy.decideTakeOpen(
        _facts(
          identity: _identity(identityUnproven: true),
          streamHasToken: true,
          streamToken: 1700000000000,
          streamLive: true,
        ),
      );
      expect(unprovenLive.mode, TakeOpenMode.resume);
      expect(unprovenLive.reason, 'in-process live stream identity');
    });

    test('a different in-process stream token is unproven', () {
      final plan = policy.decideTakeOpen(
        _facts(
          identity: null,
          streamHasToken: true,
          streamToken: 1700000000001,
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'no persisted identity');
      expect(plan.identityUnproven, isTrue);
    });

    test('another take token owns the file id', () {
      final plan = policy.decideTakeOpen(
        _facts(
          identity: _identity(token: 1700000000001),
          callerToken: 1700000000000,
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'file id belongs to another take');
    });

    test('an owner change is a boundary; background never resumes an App take',
        () {
      final identity = _identity(owner: TakeOwner.app);
      final toDevice = policy.decideTakeOpen(
        _facts(identity: identity, callerOwner: TakeOwner.device),
      );
      expect(toDevice.mode, TakeOpenMode.fresh);
      expect(toDevice.reason, 'take owner changed');
      expect(
        toDevice.identityUnproven,
        isTrue,
        reason: 'the App take exists but the caller is not it',
      );

      final toBackground = policy.decideTakeOpen(
        _facts(identity: identity, callerOwner: TakeOwner.background),
      );
      expect(toBackground.mode, TakeOpenMode.fresh);
      expect(toBackground.reason, 'take owner changed');
    });

    test('background never resumes even when the token matches', () {
      final identity = _identity();
      final plan = policy.decideTakeOpen(
        _facts(
          identity: identity,
          callerOwner: TakeOwner.background,
          streamHasToken: true,
          streamToken: identity.token,
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'take owner changed');
      expect(plan.identityUnproven, isTrue);
    });

    test('an identity that does not name this file is fresh', () {
      final missing = policy.decideTakeOpen(
        _facts(
          identity: TakeIdentity(
            token: 1700000000000,
            fileId: null,
            owner: TakeOwner.app,
            phase: TakePhase.live,
            startedAt: _at(0),
            updatedAt: _at(1),
            deviceSerial: 'DEV-A',
          ),
          fileId: 123,
        ),
      );
      expect(missing.mode, TakeOpenMode.fresh);
      expect(missing.reason, 'identity does not name this file');

      final other = policy.decideTakeOpen(
        _facts(
          identity: _identity(fileId: _fileIdAt(_at(10))),
          fileId: _fileIdAt(_at(20)),
        ),
      );
      expect(other.mode, TakeOpenMode.fresh);
      expect(other.reason, 'identity does not name this file');
    });

    test('a persisted identity that was unproven stays fresh', () {
      final plan = policy.decideTakeOpen(
        _facts(identity: _identity(identityUnproven: true)),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'persisted identity was unproven');
      expect(plan.identityUnproven, isTrue);
    });

    test('a pre-start/reused file id is fresh and unproven', () {
      final fromIdentity = policy.decideTakeOpen(
        _facts(identity: _identity(fileIdWasPreExisting: true)),
      );
      expect(fromIdentity.mode, TakeOpenMode.fresh);
      expect(fromIdentity.reason, 'file id was in the pre-start inventory');
      expect(fromIdentity.identityUnproven, isTrue);

      final fromFacts = policy.decideTakeOpen(
        _facts(identity: _identity(), fileWasPreExisting: true),
      );
      expect(fromFacts.mode, TakeOpenMode.fresh);
      expect(fromFacts.identityUnproven, isTrue);
    });

    test('an identity whose own pre-start inventory names the id is fresh', () {
      // ⑤: the journal row may itself carry the pre-start snapshot (a cold
      // process has no `_AppTake` to ask). It is still proof the id predates
      // the take, so append/delete must stay disabled.
      final fileId = _fileIdAt(_at(1));
      final plan = policy.decideTakeOpen(
        _facts(
          identity: _identity(preStartIds: {fileId}),
          fileId: fileId,
          deviceReportsSameFile: true,
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'file id was in the pre-start inventory');
      expect(plan.identityUnproven, isTrue);
    });

    test('terminal phases (finalized/superseded) are fresh', () {
      for (final phase in [TakePhase.finalized, TakePhase.superseded]) {
        final plan = policy.decideTakeOpen(
          _facts(identity: _identity(phase: phase)),
        );
        expect(plan.mode, TakeOpenMode.fresh, reason: 'phase $phase');
        expect(plan.reason, 'terminal phase ${phase.name}');
      }
    });

    test('a prepare that never reached 01 is fresh and unproven', () {
      final plan = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            token: 1700000000000,
            phase: TakePhase.preparing,
          ),
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'phase preparing is not resumable');
      expect(plan.identityUnproven, isTrue);
    });

    test('a different recorder serial is fresh and unproven', () {
      final plan = policy.decideTakeOpen(
        _facts(identity: _identity(deviceSerial: 'DEV-A'), deviceSerial: 'DEV-B'),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'device id changed');
      expect(plan.identityUnproven, isTrue);
    });

    test('a file id older than the take is fresh and unproven', () {
      final start = _at(0);
      final oldId = _fileIdAt(start.subtract(const Duration(minutes: 5)));
      final plan = policy.decideTakeOpen(
        _facts(
          identity: _identity(fileId: oldId, startedAt: start),
          fileId: oldId,
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'file id time is not compatible with the take');
      expect(plan.identityUnproven, isTrue);

      // A non-RTC number can never be proven either.
      final notEpoch = policy.decideTakeOpen(
        _facts(identity: _identity(fileId: 42), fileId: 42),
      );
      expect(notEpoch.mode, TakeOpenMode.fresh);
      expect(notEpoch.reason, 'file id time is not compatible with the take');
    });

    test('a known transport duration may not move backwards', () {
      final backwards = policy.decideTakeOpen(
        _facts(
          identity: _identity(transportDurationMs: 40),
          transportDurationMs: 39,
        ),
      );
      expect(backwards.mode, TakeOpenMode.fresh);
      expect(backwards.reason, 'transport duration moved backwards');
      expect(backwards.identityUnproven, isTrue);

      // The veto is owner-independent: a device-key pause would otherwise
      // resume on the same-file report alone.
      final deviceBackwards = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.paused,
            transportDurationMs: 40,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          transportDurationMs: 39,
          deviceReportsSameFile: true,
        ),
      );
      expect(deviceBackwards.mode, TakeOpenMode.fresh);
      expect(deviceBackwards.reason, 'transport duration moved backwards');

      // Growth across a pause is the expected shape of a long-pause resume.
      final grown = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            phase: TakePhase.paused,
            transportDurationMs: 40,
          ),
          transportDurationMs: 41,
          deviceReportsSameFile: true,
        ),
      );
      expect(grown.mode, TakeOpenMode.resume);

      // `null` and `0` are both "unknown" (a missing list field parses as 0);
      // an unknown value never vetoes a resume. This is the documented
      // boundary of the *advisory* duration: only a known value that shrank
      // is a conflict.
      for (final current in <int?>[null, 0]) {
        final unknownCurrent = policy.decideTakeOpen(
          _facts(
            identity: _identity(
              phase: TakePhase.paused,
              transportDurationMs: 40,
            ),
            transportDurationMs: current,
            deviceReportsSameFile: true,
          ),
        );
        expect(
          unknownCurrent.mode,
          TakeOpenMode.resume,
          reason: 'current duration $current is unknown, not a reset',
        );
      }
      for (final persisted in <int?>[null, 0]) {
        final unknownPersisted = policy.decideTakeOpen(
          _facts(
            identity: _identity(
              phase: TakePhase.paused,
              transportDurationMs: persisted,
            ),
            transportDurationMs: 41,
            deviceReportsSameFile: true,
          ),
        );
        expect(
          unknownPersisted.mode,
          TakeOpenMode.resume,
          reason: 'persisted duration $persisted is unknown',
        );
      }
    });
  });

  group('decideTakeOpen — resumable phases', () {
    test('an App live take appends', () {
      final plan = policy.decideTakeOpen(_facts(identity: _identity()));
      expect(plan.mode, TakeOpenMode.resume);
      expect(plan.reason, 'same App take');
      expect(plan.token, 1700000000000);
    });

    test('a paused App take needs current proof to append', () {
      // ①: a long pause closes the live sink. The journal alone is not enough
      // evidence — a reused id must never append into the paused take.
      final noProof = policy.decideTakeOpen(
        _facts(identity: _identity(phase: TakePhase.paused)),
      );
      expect(noProof.mode, TakeOpenMode.fresh);
      expect(noProof.reason, 'paused take without a current-file report');
      expect(noProof.identityUnproven, isTrue);

      final denied = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.paused),
          deviceReportsSameFile: false,
        ),
      );
      expect(denied.mode, TakeOpenMode.fresh);
      expect(denied.identityUnproven, isTrue);

      final reported = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.paused),
          deviceReportsSameFile: true,
        ),
      );
      expect(reported.mode, TakeOpenMode.resume);

      // The sink still open under this token is the strongest in-process
      // proof (a short pause that never finalized). It must carry both the
      // live flag and the same token; the flag alone is not evidence.
      final liveSink = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.paused),
          streamLive: true,
          streamHasToken: true,
          streamToken: 1700000000000,
        ),
      );
      expect(liveSink.mode, TakeOpenMode.resume);

      final historicalToken = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.paused),
          streamHasToken: true,
          streamToken: 1700000000000,
        ),
      );
      expect(historicalToken.mode, TakeOpenMode.fresh);
      expect(historicalToken.identityUnproven, isTrue);

      // A user-issued resume is one piece of evidence: a null device report
      // cannot veto it, but a report of another file still can.
      final explicit = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.paused),
          explicitResume: true,
        ),
      );
      expect(explicit.mode, TakeOpenMode.resume);

      final explicitDenied = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.paused),
          explicitResume: true,
          deviceReportsSameFile: false,
        ),
      );
      expect(explicitDenied.mode, TakeOpenMode.fresh);
      expect(explicitDenied.identityUnproven, isTrue);
    });

    test('an unproven identity never resumes, even when paused and explicit',
        () {
      // An unproven boundary is fail-closed before every later proof.
      // A paused row would otherwise hit the paused/duration/explicit branches
      // below; none of them may turn "ownership was never proven" into a
      // confirmed append.
      final unprovenApp = _identity(
        phase: TakePhase.paused,
        identityUnproven: true,
      );
      for (final facts in <TakeOpenFacts>[
        _facts(identity: unprovenApp),
        _facts(identity: unprovenApp, deviceReportsSameFile: true),
        _facts(identity: unprovenApp, explicitResume: true),
        _facts(
          identity: unprovenApp,
          explicitResume: true,
          deviceReportsSameFile: true,
        ),
      ]) {
        final plan = policy.decideTakeOpen(facts);
        expect(plan.mode, TakeOpenMode.fresh);
        expect(plan.reason, 'persisted identity was unproven');
        expect(plan.identityUnproven, isTrue);
      }

      // The same gate covers a device take's paused/duration branches: a
      // journal row written by the controller for a device/background
      // starting/paused boundary is unproven, so it can never resume from the
      // persisted row alone.
      final unprovenDevice = _identity(
        token: -3,
        owner: TakeOwner.device,
        phase: TakePhase.paused,
        identityUnproven: true,
        transportDurationMs: 40,
      );
      for (final facts in <TakeOpenFacts>[
        _facts(
          identity: unprovenDevice,
          callerToken: -3,
          callerOwner: TakeOwner.device,
          deviceReportsSameFile: true,
        ),
        _facts(
          identity: unprovenDevice,
          callerToken: -3,
          callerOwner: TakeOwner.device,
          deviceReportsSameFile: true,
          transportDurationMs: 40,
        ),
      ]) {
        final plan = policy.decideTakeOpen(facts);
        expect(plan.mode, TakeOpenMode.fresh);
        expect(plan.reason, 'persisted identity was unproven');
        expect(plan.identityUnproven, isTrue);
      }

      // A still-open in-process sink is direct proof of the current write, so
      // that one branch deliberately stays able to resume.
      final liveSink = policy.decideTakeOpen(
        _facts(
          identity: unprovenDevice,
          callerToken: -3,
          callerOwner: TakeOwner.device,
          streamHasToken: true,
          streamToken: -3,
          streamLive: true,
        ),
      );
      expect(liveSink.mode, TakeOpenMode.resume);
      expect(liveSink.reason, 'in-process live stream identity');
    });

    test('a terminal identity is never revived by a live sink', () {
      // ④: a real stop is terminal even if a stale sink/token table still
      // exists. The live-sink branch must keep the terminal check first.
      final plan = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.finalized),
          streamHasToken: true,
          streamToken: 1700000000000,
          streamLive: true,
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.reason, 'terminal phase finalized');
    });

    test('an interrupted App take needs the device to report the same file',
        () {
      final without = policy.decideTakeOpen(
        _facts(identity: _identity(phase: TakePhase.interrupted)),
      );
      expect(without.mode, TakeOpenMode.fresh);
      expect(
        without.reason,
        'interrupted take without a current-file report',
      );
      expect(without.identityUnproven, isTrue);

      final denied = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.interrupted),
          deviceReportsSameFile: false,
        ),
      );
      expect(denied.mode, TakeOpenMode.fresh);

      final proven = policy.decideTakeOpen(
        _facts(
          identity: _identity(phase: TakePhase.interrupted),
          deviceReportsSameFile: true,
        ),
      );
      expect(proven.mode, TakeOpenMode.resume);
    });

    test('a device take resumes only from a proven live edge plus current proof',
        () {
      // A device take has no App token. It may append only when its own journal
      // recorded a live edge (`liveObserved`) *and* the current start carries
      // in-process or same-file device proof that this exact take is still
      // open. A pause before the first live edge never has `liveObserved`, so a
      // same-id report alone can never turn it into an append.
      final identity = _identity(owner: TakeOwner.device, token: -3);
      final noProof = policy.decideTakeOpen(
        _facts(identity: identity, callerToken: -3, callerOwner: TakeOwner.device),
      );
      expect(noProof.mode, TakeOpenMode.fresh);
      expect(noProof.reason, 'device take boundary is not provable');
      expect(noProof.identityUnproven, isTrue);

      // `starting` has no live edge yet, so the open is always fresh. The row
      // itself is proven unless the device already pins this id to another
      // file; that is a fresh/live boundary fact, not App ownership.
      final startingProven = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.starting,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          deviceReportsSameFile: true,
        ),
      );
      expect(startingProven.mode, TakeOpenMode.fresh);
      expect(startingProven.identityUnproven, isFalse);

      final startingContradicted = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.starting,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          deviceReportsSameFile: false,
        ),
      );
      expect(startingContradicted.mode, TakeOpenMode.fresh);
      expect(startingContradicted.identityUnproven, isTrue);

      final sameProcess = policy.decideTakeOpen(
        _facts(
          identity: identity,
          callerToken: -3,
          callerOwner: TakeOwner.device,
          streamHasToken: true,
          streamToken: -3,
          streamLive: true,
        ),
      );
      expect(sameProcess.mode, TakeOpenMode.resume);
      expect(sameProcess.reason, 'in-process live stream identity');

      // The token map survives finalization; only the still-open sink is live
      // proof. A long pause closes the sink and must fail closed.
      final closedSink = policy.decideTakeOpen(
        _facts(
          identity: identity,
          callerToken: -3,
          callerOwner: TakeOwner.device,
          streamHasToken: true,
          streamToken: -3,
        ),
      );
      expect(closedSink.mode, TakeOpenMode.fresh);
      expect(closedSink.reason, 'device take boundary is not provable');
      expect(closedSink.identityUnproven, isTrue);

      final unprovenLive = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            identityUnproven: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          streamHasToken: true,
          streamToken: -3,
          streamLive: true,
        ),
      );
      expect(
        unprovenLive.mode,
        TakeOpenMode.resume,
        reason: 'a still-open sink proves the in-process write',
      );

      final unprovenClosed = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            identityUnproven: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          streamHasToken: true,
          streamToken: -3,
        ),
      );
      expect(unprovenClosed.mode, TakeOpenMode.fresh);
      expect(unprovenClosed.reason, 'persisted identity was unproven');
      expect(unprovenClosed.identityUnproven, isTrue);

      // A paused device take that reached live can append while the device
      // still reports this exact file. This is coverage ①: a long pause (sink
      // closed) plus the current-file report preserves the old export.
      final paused = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.paused,
            liveObserved: true,
            transportDurationMs: 40,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          transportDurationMs: 41,
          deviceReportsSameFile: true,
        ),
      );
      expect(paused.mode, TakeOpenMode.resume);
      expect(paused.reason, 'device take paused on the same file');

      final pausedLiveSink = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.paused,
            liveObserved: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          streamHasToken: true,
          streamToken: -3,
          streamLive: true,
        ),
      );
      expect(
        pausedLiveSink.mode,
        TakeOpenMode.resume,
        reason: 'a short pause keeps the same in-process sink',
      );

      // Pre-live pause boundary: a pause before the first live edge has no liveObserved,
      // so even a same-id report must quarantine the old export.
      final pausedBeforeLive = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.paused,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          deviceReportsSameFile: true,
        ),
      );
      expect(pausedBeforeLive.mode, TakeOpenMode.fresh);
      expect(pausedBeforeLive.reason, 'device take pause is not provable');
      expect(pausedBeforeLive.identityUnproven, isTrue);

      final pausedUnknown = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.paused,
            liveObserved: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
        ),
      );
      expect(
        pausedUnknown.mode,
        TakeOpenMode.fresh,
        reason: 'a null device report is not current proof for a device take',
      );
      expect(pausedUnknown.identityUnproven, isTrue);

      final pausedElsewhere = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.paused,
            liveObserved: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          deviceReportsSameFile: false,
        ),
      );
      expect(pausedElsewhere.mode, TakeOpenMode.fresh);
      expect(pausedElsewhere.identityUnproven, isTrue);

      // The user hint only proves intent, not that the device is still on the
      // same take: it cannot replace the current same-file report.
      final pausedExplicitOnly = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            phase: TakePhase.paused,
            liveObserved: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          explicitResume: true,
        ),
      );
      expect(pausedExplicitOnly.mode, TakeOpenMode.fresh);
      expect(pausedExplicitOnly.identityUnproven, isTrue);

      final byDuration = policy.decideTakeOpen(
        _facts(
          identity: identity,
          callerToken: -3,
          callerOwner: TakeOwner.device,
          transportDurationMs: 40,
          deviceReportsSameFile: true,
        ),
      );
      expect(
        byDuration.mode,
        TakeOpenMode.fresh,
        reason: 'equality alone cannot prove a device take without duration',
      );

      // A device row that never reached live cannot be proven by a matching
      // duration either.
      final durationWithoutLiveEdge = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            transportDurationMs: 40,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          transportDurationMs: 40,
          deviceReportsSameFile: true,
        ),
      );
      expect(durationWithoutLiveEdge.mode, TakeOpenMode.fresh);
      expect(durationWithoutLiveEdge.identityUnproven, isTrue);

      final durationMatch = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            transportDurationMs: 40,
            liveObserved: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          transportDurationMs: 40,
          deviceReportsSameFile: true,
        ),
      );
      expect(durationMatch.mode, TakeOpenMode.resume);
      expect(durationMatch.reason, 'device take matched by transport duration');

      final unprovenDurationMatch = policy.decideTakeOpen(
        _facts(
          identity: _identity(
            owner: TakeOwner.device,
            token: -3,
            transportDurationMs: 40,
            liveObserved: true,
            identityUnproven: true,
          ),
          callerToken: -3,
          callerOwner: TakeOwner.device,
          transportDurationMs: 40,
          deviceReportsSameFile: true,
        ),
      );
      expect(
        unprovenDurationMatch.mode,
        TakeOpenMode.fresh,
        reason: 'an unproven row stays fail-closed before the duration branch',
      );
    });
  });

  group('TakeIdentity model', () {
    test('JSON round-trips every fact', () {
      final identity = _identity(
        phase: TakePhase.paused,
        transportDurationMs: 41,
        preStartIds: const {11, 3},
        exactPath: '/tmp/exports/42.opus',
        fileIdWasPreExisting: true,
        liveObserved: true,
        identityUnproven: true,
      );
      final decoded = TakeIdentity.fromJson(identity.toJson());
      expect(decoded, isNotNull);
      expect(decoded!.token, identity.token);
      expect(decoded.fileId, identity.fileId);
      expect(decoded.owner, identity.owner);
      expect(decoded.phase, identity.phase);
      expect(decoded.startedAt, identity.startedAt);
      expect(decoded.updatedAt, identity.updatedAt);
      expect(decoded.deviceSerial, identity.deviceSerial);
      expect(decoded.transportDurationMs, 41);
      expect(decoded.preStartIds, {3, 11});
      expect(decoded.exactPath, '/tmp/exports/42.opus');
      expect(decoded.fileIdWasPreExisting, isTrue);
      expect(decoded.liveObserved, isTrue);
      expect(decoded.identityUnproven, isTrue);
    });

    test('liveObserved is written, parsed by phase for legacy rows, and '
        'monotonic under copyWith', () {
      // The field is part of the v1 schema without a version bump. A legacy
      // `live` row is the one row whose phase itself proves the live edge; a
      // legacy `paused`/`starting` row must stay false (fail closed).
      final liveJson = _identity(phase: TakePhase.live).toJson();
      expect(liveJson['liveObserved'], isFalse);
      final legacyLive = Map<String, dynamic>.from(liveJson)
        ..remove('liveObserved');
      expect(TakeIdentity.fromJson(legacyLive)!.liveObserved, isTrue);

      final pausedJson = _identity(phase: TakePhase.paused).toJson()
        ..remove('liveObserved');
      expect(TakeIdentity.fromJson(pausedJson)!.liveObserved, isFalse);
      final startingJson = _identity(phase: TakePhase.starting).toJson()
        ..remove('liveObserved');
      expect(TakeIdentity.fromJson(startingJson)!.liveObserved, isFalse);

      // A copy can set the fact but never clear it: it is a historical
      // high-water mark of this take, not a current-state flag.
      final observed = _identity(phase: TakePhase.live, liveObserved: true);
      expect(observed.copyWith(liveObserved: false).liveObserved, isTrue);
      expect(
        observed.copyWith(phase: TakePhase.paused).liveObserved,
        isTrue,
        reason: 'a pause never loses the live edge',
      );
      expect(_identity().copyWith(liveObserved: true).liveObserved, isTrue);
    });

    test('non-positive or missing durations load as unknown', () {
      // Final design G: the journal only stores a positive observation. A
      // missing list field parses as 0, and legacy/non-positive values are
      // normalized to null on load so a zero can never look like a real
      // duration (or a backwards move).
      final json = _identity(transportDurationMs: 41).toJson();
      expect(
        TakeIdentity.fromJson({...json, 'transportDurationMs': 0})!
            .transportDurationMs,
        isNull,
      );
      expect(
        TakeIdentity.fromJson({...json, 'transportDurationMs': -7})!
            .transportDurationMs,
        isNull,
      );
      final missing = Map<String, dynamic>.from(json)
        ..remove('transportDurationMs');
      expect(TakeIdentity.fromJson(missing)!.transportDurationMs, isNull);
      expect(
        TakeIdentity.fromJson({...json, 'transportDurationMs': 41})!
            .transportDurationMs,
        41,
      );
    });

    test('unknown owner/phase and malformed tokens are rejected', () {
      final json = _identity().toJson();
      expect(
        TakeIdentity.fromJson({...json, 'owner': 'someone-else'}),
        isNull,
      );
      expect(
        TakeIdentity.fromJson({...json, 'phase': 'flying'}),
        isNull,
      );
      expect(TakeIdentity.fromJson({...json, 'token': '1'}), isNull);
      expect(TakeIdentity.fromJson({...json, 'startedAt': 'not-a-date'}), isNull);
      expect(TakeIdentity.fromJson('not-an-object'), isNull);
    });

    test('canResume requires an App live-family identity', () {
      expect(_identity().canResume, isTrue);
      for (final phase in [
        TakePhase.preparing,
        TakePhase.finalized,
        TakePhase.superseded,
      ]) {
        expect(_identity(phase: phase).canResume, isFalse, reason: phase.name);
      }
      expect(
        _identity(owner: TakeOwner.device, token: -1).canResume,
        isFalse,
      );
      expect(_identity(token: 0, phase: TakePhase.preparing).canResume, isFalse);
      expect(_identity(fileIdWasPreExisting: true).canResume, isFalse);
      expect(_identity(identityUnproven: true).canResume, isFalse);
      expect(
        _identity(preStartIds: {_fileIdAt(_at(1))}).canResume,
        isFalse,
        reason: 'a pre-start id can never be appended to',
      );
    });
  });

  group('TakeIdentityStore', () {
    late Directory dir;
    late File journal;
    final stores = <TakeIdentityStore>[];

    TakeIdentityStore newStore() {
      final store = TakeIdentityStore(debugFile: journal);
      stores.add(store);
      return store;
    }

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('anker_take_identity_');
      journal = File(p.join(dir.path, 'take_identity.json'));
    });

    tearDown(() async {
      for (final store in stores) {
        await store.close();
      }
      stores.clear();
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    });

    test('a second store instance reads the same durable identity', () async {
      final first = newStore();
      await first.load();
      final identity = _identity();
      first.record(identity);
      first.noteIssuedToken(identity.token);
      first.noteDeviceToken(-7);
      await first.flush();

      final raw = jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
      expect(raw['version'], TakeIdentityStore.schemaVersion);
      expect(raw['lastIssuedToken'], identity.token);
      expect(raw['lastDeviceToken'], -7);
      expect((raw['takes'] as List), hasLength(1));
      expect(
        (raw['fileIndex'] as Map)['${identity.fileId}'],
        identity.token,
      );

      // A restart = a brand-new store over the same file.
      final second = newStore();
      await second.load();
      expect(second.loadFailed, isFalse);
      final restored = second.identityForFile(identity.fileId!);
      expect(restored, isNotNull);
      expect(restored!.token, identity.token);
      expect(restored.phase, TakePhase.live);
      expect(restored.deviceSerial, 'DEV-A');
      expect(second.lastIssuedToken, identity.token);
      expect(second.lastDeviceToken, -7);
      expect(second.latestResumableAppTake()?.token, identity.token);
    });

    test('a corrupt journal fails closed and is never guessed', () async {
      final seed = newStore();
      await seed.load();
      seed.record(_identity());
      await seed.flush();

      await journal.writeAsString('{ this is not json', flush: true);
      final bak = File('${journal.path}.bak');
      if (await bak.exists()) await bak.delete();

      final restarted = newStore();
      await restarted.load();
      expect(restarted.loadFailed, isTrue);
      expect(restarted.takes, isEmpty);
      expect(restarted.latestResumableAppTake(), isNull);
      expect(restarted.identityForFile(_identity().fileId!), isNull);
    });

    test('the .bak is used when the target is damaged', () async {
      final seed = newStore();
      await seed.load();
      final first = _identity(token: 1700000000001);
      seed.record(first);
      await seed.flush();
      // The second write copies the first generation to `.bak`.
      seed.record(_identity(token: 1700000000002));
      await seed.flush();

      await journal.writeAsString('corrupt', flush: true);
      final restarted = newStore();
      await restarted.load();
      expect(restarted.loadFailed, isFalse);
      expect(
        restarted.identityForToken(1700000000001),
        isNotNull,
        reason: 'the recovery copy still names the first take',
      );
      expect(
        restarted.identityForToken(1700000000002),
        isNull,
        reason: 'the damaged generation cannot be recovered',
      );
    });

    test('an unsupported schema version fails closed', () async {
      await journal.parent.create(recursive: true);
      await journal.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': TakeIdentityStore.schemaVersion + 1,
          'takes': <dynamic>[],
        }),
      );
      final store = newStore();
      await store.load();
      expect(store.loadFailed, isTrue);
      expect(store.latestResumableAppTake(), isNull);
    });

    test('a failed write marks its token as unpersisted', () async {
      // The journal path lives "under" a regular file, so creating the parent
      // directory (and every write) must fail.
      final blocker = File(p.join(dir.path, 'blocker'));
      await blocker.writeAsString('not a directory');
      final broken = File(p.join(blocker.path, 'take_identity.json'));
      final store = TakeIdentityStore(debugFile: broken);
      await store.load();
      expect(store.loadFailed, isFalse, reason: 'no journal exists yet');
      store.record(_identity(token: 1700000000009));
      await store.flush();
      expect(store.hasUnpersistedToken(1700000000009), isTrue);
      expect(store.failedTokens, contains(1700000000009));
      await store.close();
    });

    test('tokens keep independent monotonic namespaces across a restart',
        () async {
      final first = newStore();
      await first.load();
      first.noteIssuedToken(1700000000100);
      first.noteIssuedToken(1700000000050); // older: ignored
      first.noteDeviceToken(-2);
      first.noteDeviceToken(-1); // less negative: ignored
      await first.flush();

      final second = newStore();
      await second.load();
      expect(second.lastIssuedToken, 1700000000100);
      expect(second.lastDeviceToken, -2);
    });

    test('supersedeOtherAppTakes only retires non-terminal App identities',
        () async {
      final store = newStore();
      await store.load();
      final now = _at(100);
      final first = _identity(token: 1700000000100, updatedAt: now);
      final second = _identity(token: 1700000000101, updatedAt: now);
      final done = _identity(
        token: 1700000000102,
        phase: TakePhase.finalized,
        updatedAt: now,
      );
      store.record(first);
      store.record(second);
      store.record(done);
      store.supersedeOtherAppTakes(exceptToken: first.token, now: now);
      await store.flush();

      expect(store.identityForToken(first.token)!.phase, TakePhase.live);
      expect(store.identityForToken(second.token)!.phase, TakePhase.superseded);
      expect(
        store.identityForToken(done.token)!.phase,
        TakePhase.finalized,
        reason: 'a terminal entry is never rewritten',
      );
      expect(store.latestResumableAppTake()!.token, first.token);
    });

    test('a supersede with no candidate writes nothing', () async {
      final store = newStore();
      await store.load();
      final commits = store.debugCommittedWrites;
      expect(
        commits,
        0,
        reason: 'a fresh load of a missing journal must not write',
      );

      store.supersedeOtherAppTakes(exceptToken: 1);
      await store.flush();

      expect(store.debugCommittedWrites, commits);
      expect(await journal.exists(), isFalse);
      expect(await File('${journal.path}.bak').exists(), isFalse);
    });

    test('terminal and device rows are not a supersede candidate', () async {
      final store = newStore();
      await store.load();
      final now = _at(100);
      final done = _identity(
        token: 1700000000200,
        fileId: _fileIdAt(_at(1)),
        phase: TakePhase.finalized,
        updatedAt: now,
      );
      final device = _identity(
        token: -1700000000201,
        fileId: _fileIdAt(_at(20)),
        owner: TakeOwner.device,
        updatedAt: now,
      );
      store.record(done);
      store.record(device);
      await store.flush();
      final commits = store.debugCommittedWrites;
      final bytesBefore = await journal.readAsBytes();

      store.supersedeOtherAppTakes(exceptToken: done.token, now: _at(200));
      await store.flush();

      expect(store.debugCommittedWrites, commits);
      expect(await journal.readAsBytes(), bytesBefore);
      expect(store.identityForToken(done.token)!.phase, TakePhase.finalized);
      expect(store.identityForToken(done.token)!.updatedAt, now);
      expect(store.identityForToken(device.token)!.phase, TakePhase.live);
      expect(store.identityForToken(device.token)!.updatedAt, now);
    });

    test('a real supersede commits exactly once', () async {
      final store = newStore();
      await store.load();
      final now = _at(100);
      final first = _identity(
        token: 1700000000300,
        fileId: _fileIdAt(_at(1)),
        updatedAt: now,
      );
      final second = _identity(
        token: 1700000000301,
        fileId: _fileIdAt(_at(20)),
        updatedAt: now,
      );
      store.record(first);
      store.record(second);
      await store.flush();
      final commits = store.debugCommittedWrites;

      store.supersedeOtherAppTakes(exceptToken: first.token, now: _at(200));
      await store.flush();

      expect(store.debugCommittedWrites, commits + 1);
      expect(store.identityForToken(first.token)!.phase, TakePhase.live);
      expect(store.identityForToken(second.token)!.phase, TakePhase.superseded);
      expect(store.latestResumableAppTake()!.token, first.token);
    });

    test('newest identity wins for a reused file id', () async {
      final store = newStore();
      await store.load();
      final fileId = _fileIdAt(_at(0));
      final older = _identity(
        token: 1700000000200,
        fileId: fileId,
        updatedAt: _at(10),
      );
      final newer = _identity(
        token: 1700000000201,
        fileId: fileId,
        updatedAt: _at(20),
      );
      store.record(older);
      store.record(newer);
      expect(store.identityForFile(fileId)!.token, newer.token);
      await store.flush();
    });

    test('preparing entries stay bounded', () async {
      final store = newStore();
      await store.load();
      for (var i = 0; i < TakeIdentityStore.maxPreparingEntries + 2; i++) {
        store.record(
          _identity(
            token: 0,
            phase: TakePhase.preparing,
            startedAt: _at(i),
            updatedAt: _at(i),
          ),
        );
      }
      expect(
        store.takes.where((take) => take.phase == TakePhase.preparing),
        hasLength(TakeIdentityStore.maxPreparingEntries),
      );
    });

    test('a repeated live edge never rewrites the journal', () async {
      final store = newStore();
      await store.load();
      final live = _identity();
      expect(store.record(live), isTrue);
      await store.flush();
      final commits = store.debugCommittedWrites;
      for (var i = 1; i <= 10; i++) {
        expect(
          store.record(live.copyWith(updatedAt: _at(100 + i))),
          isFalse,
          reason: 'a 50 Hz live edge with unchanged facts is not a transition',
        );
      }
      await store.flush();
      expect(store.debugCommittedWrites, commits);
      expect(store.identityForToken(live.token)!.phase, TakePhase.live);
    });

    test('the phase only moves forward', () async {
      // ②: a late slice may publish a live state after the take paused. The
      // store is the single gate that keeps the journal at `paused`.
      final store = newStore();
      await store.load();
      final live = _identity(phase: TakePhase.live);
      expect(store.record(live), isTrue);
      final paused = live.copyWith(
        phase: TakePhase.paused,
        updatedAt: _at(10),
      );
      expect(store.record(paused), isTrue);
      expect(store.identityForToken(live.token)!.phase, TakePhase.paused);

      for (final phase in [
        TakePhase.live,
        TakePhase.starting,
        TakePhase.preparing,
      ]) {
        expect(
          store.record(live.copyWith(phase: phase, updatedAt: _at(11))),
          isFalse,
          reason: '${phase.name} must not move the phase backwards',
        );
        expect(store.identityForToken(live.token)!.phase, TakePhase.paused);
      }
    });

    test('liveObserved is normalized on a live write and never lost', () async {
      final store = newStore();
      await store.load();
      final token = -1700000000501;
      final fileId = _fileIdAt(_at(1));
      // A live write is this take's own proof even when the caller omits the
      // flag (the controller also writes it explicitly).
      expect(
        store.record(
          _identity(
            token: token,
            owner: TakeOwner.device,
            phase: TakePhase.live,
            fileId: fileId,
            liveObserved: false,
          ),
        ),
        isTrue,
      );
      expect(store.identityForToken(token)!.liveObserved, isTrue);
      expect(store.identityForToken(token)!.identityUnproven, isFalse);

      // The pause write keeps the live edge; a device take may stay proven
      // without ever becoming App ownership or resumable.
      expect(
        store.record(
          _identity(
            token: token,
            owner: TakeOwner.device,
            phase: TakePhase.paused,
            fileId: fileId,
            updatedAt: _at(10),
          ),
        ),
        isTrue,
      );
      final paused = store.identityForToken(token)!;
      expect(paused.phase, TakePhase.paused);
      expect(paused.liveObserved, isTrue);
      expect(paused.identityUnproven, isFalse);
      expect(paused.canResume, isFalse,
          reason: 'liveObserved never grants App ownership');

      // A later live re-write is a lower phase: rejected, and the merge may
      // not change anything either.
      expect(
        store.record(
          _identity(
            token: token,
            owner: TakeOwner.device,
            phase: TakePhase.live,
            fileId: fileId,
            updatedAt: _at(11),
          ),
        ),
        isFalse,
      );
      expect(store.identityForToken(token)!.phase, TakePhase.paused);
      expect(store.identityForToken(token)!.liveObserved, isTrue);
    });

    test('a pre-live pause stays unproven and a late live write cannot set '
        'liveObserved', () async {
      final store = newStore();
      await store.load();
      final token = -1700000000502;
      final fileId = _fileIdAt(_at(1));
      expect(
        store.record(
          _identity(
            token: token,
            owner: TakeOwner.device,
            phase: TakePhase.starting,
            fileId: fileId,
          ),
        ),
        isTrue,
      );
      expect(store.identityForToken(token)!.liveObserved, isFalse);
      expect(
        store.record(
          _identity(
            token: token,
            owner: TakeOwner.device,
            phase: TakePhase.paused,
            fileId: fileId,
            updatedAt: _at(10),
            identityUnproven: true,
          ),
        ),
        isTrue,
      );
      final paused = store.identityForToken(token)!;
      expect(paused.phase, TakePhase.paused);
      expect(paused.liveObserved, isFalse);
      expect(paused.identityUnproven, isTrue);

      // A late live edge after the pause is rejected before the merge, so it
      // cannot retroactively prove the pre-live pause.
      expect(
        store.record(
          _identity(
            token: token,
            owner: TakeOwner.device,
            phase: TakePhase.live,
            fileId: fileId,
            updatedAt: _at(11),
          ),
        ),
        isFalse,
      );
      final after = store.identityForToken(token)!;
      expect(after.phase, TakePhase.paused);
      expect(after.liveObserved, isFalse,
          reason: 'the rejected write must not set the live edge');
      expect(after.identityUnproven, isTrue);

      // The same holds after a restart: the journal keeps the fail-closed row.
      await store.flush();
      final reopened = newStore();
      await reopened.load();
      expect(reopened.identityForToken(token)!.phase, TakePhase.paused);
      expect(reopened.identityForToken(token)!.liveObserved, isFalse);
      expect(reopened.identityForToken(token)!.identityUnproven, isTrue);
    });

    test('legacy duplicate rows fold with the unioned live edge', () async {
      // Older builds could hold several rows for one token. The fold unions
      // facts, so a live row proves the edge while a stale unproven flag on a
      // second row stays sticky.
      final token = -1700000000503;
      final fileId = _fileIdAt(_at(1));
      final base = _identity(
        token: token,
        owner: TakeOwner.device,
        fileId: fileId,
      );
      await journal.parent.create(recursive: true);
      await journal.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': TakeIdentityStore.schemaVersion,
          'lastIssuedToken': 0,
          'lastDeviceToken': token,
          'takes': <Map<String, dynamic>>[
            <String, dynamic>{
              ...base.toJson(),
              'phase': 'live',
              'liveObserved': true,
              'updatedAt': _at(1).toIso8601String(),
            },
            <String, dynamic>{
              ...base.toJson(),
              'phase': 'paused',
              'liveObserved': false,
              'identityUnproven': true,
              'updatedAt': _at(2).toIso8601String(),
            },
          ],
          'fileIndex': <String, dynamic>{'$fileId': token},
        }),
      );
      final store = newStore();
      await store.load();
      final folded = store.identityForToken(token)!;
      expect(folded.phase, TakePhase.paused);
      expect(folded.liveObserved, isTrue);
      expect(folded.identityUnproven, isTrue,
          reason: 'unproven is sticky across folded rows');
      expect(store.takes, hasLength(1));
    });

    test('a terminal identity only accepts a same-phase supplement', () async {
      final store = newStore();
      await store.load();
      final token = 1700000000300;
      final finalized = _identity(token: token, phase: TakePhase.finalized);
      expect(store.record(finalized), isTrue);
      for (final phase in [
        TakePhase.live,
        TakePhase.paused,
        TakePhase.starting,
        TakePhase.stopping,
      ]) {
        expect(
          store.record(
            _identity(token: token, phase: phase, updatedAt: _at(20)),
          ),
          isFalse,
        );
        expect(store.identityForToken(token)!.phase, TakePhase.finalized);
      }
      expect(
        store.record(
          _identity(
            token: token,
            phase: TakePhase.finalized,
            updatedAt: _at(21),
            exactPath: '/tmp/exports/42.opus',
          ),
        ),
        isTrue,
        reason: 'a finalized take may still receive its exact path',
      );
      expect(
        store.identityForToken(token)!.exactPath,
        '/tmp/exports/42.opus',
      );

      // `superseded` is terminal as well: a late `finalized` must not replace
      // it (the take was retired, not completed).
      final supersededToken = 1700000000301;
      store.record(
        _identity(token: supersededToken, phase: TakePhase.superseded),
      );
      expect(
        store.record(
          _identity(
            token: supersededToken,
            phase: TakePhase.finalized,
            updatedAt: _at(22),
          ),
        ),
        isFalse,
      );
      expect(
        store.identityForToken(supersededToken)!.phase,
        TakePhase.superseded,
      );
    });

    test('conflicting file/device facts keep the first value and go unproven',
        () async {
      final store = newStore();
      await store.load();
      final token = 1700000000400;
      final start = _at(0);
      final firstId = _fileIdAt(start.add(const Duration(seconds: 1)));
      final secondId = _fileIdAt(start.add(const Duration(seconds: 2)));
      store.record(
        _identity(token: token, fileId: firstId, deviceSerial: 'DEV-A'),
      );
      expect(
        store.record(
          _identity(
            token: token,
            fileId: secondId,
            deviceSerial: 'DEV-B',
            updatedAt: _at(11),
          ),
        ),
        isTrue,
      );
      final merged = store.identityForToken(token)!;
      expect(merged.fileId, firstId, reason: 'the first binding wins');
      expect(merged.deviceSerial, 'DEV-A');
      expect(merged.identityUnproven, isTrue);
    });

    test('pre-start ids are unioned and a known duration never shrinks',
        () async {
      final store = newStore();
      await store.load();
      final token = 1700000000500;
      final fileId = _fileIdAt(_at(2));
      final preStartId = _fileIdAt(_at(1));
      expect(
        store.record(
          _identity(
            token: token,
            fileId: fileId,
            preStartIds: {preStartId},
            transportDurationMs: 100,
          ),
        ),
        isTrue,
      );
      expect(
        store.record(
          _identity(
            token: token,
            fileId: fileId,
            updatedAt: _at(12),
            transportDurationMs: 0,
            exactPath: '/tmp/exports/x.opus',
          ),
        ),
        isTrue,
        reason: 'the exact path is new information',
      );
      final merged = store.identityForToken(token)!;
      expect(merged.preStartIds, {preStartId},
          reason: 'an empty update loses nothing');
      expect(merged.transportDurationMs, 100,
          reason: 'unknown (0) never replaces a known duration');
      expect(store.wasPreStartId(preStartId), isTrue);
      expect(store.wasPreStartId(fileId), isFalse);

      store.record(
        _identity(
          token: token,
          fileId: fileId,
          updatedAt: _at(13),
          transportDurationMs: 120,
        ),
      );
      expect(store.identityForToken(token)!.transportDurationMs, 120);

      await store.flush();
      final restarted = newStore();
      await restarted.load();
      expect(restarted.wasPreStartId(preStartId), isTrue,
          reason: 'the pre-start inventory survives a restart');
    });

    test('a legacy zero duration in the journal loads as unknown', () async {
      // Final design G: `fromJson` normalizes a legacy/non-positive duration
      // to null on load. This is the durable path a real old journal takes; a
      // raw in-memory 0 is not representable after load, so later merges only
      // ever compare null/positive values.
      final store = newStore();
      final token = 1700000000550;
      final fileId = _fileIdAt(_at(1));
      final legacy = _identity(
        token: token,
        fileId: fileId,
        phase: TakePhase.paused,
        startedAt: _at(0),
        updatedAt: _at(1),
        transportDurationMs: 0,
      );
      expect(legacy.toJson()['transportDurationMs'], 0,
          reason: 'the raw legacy shape really holds a zero');
      await journal.parent.create(recursive: true);
      await journal.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': TakeIdentityStore.schemaVersion,
          'lastIssuedToken': token,
          'lastDeviceToken': 0,
          'takes': [legacy.toJson()],
          'fileIndex': <String, dynamic>{'$fileId': token},
        }),
      );

      await store.load();
      expect(store.identityForToken(token)!.transportDurationMs, isNull,
          reason: '0 means unknown, never a real duration');
      expect(store.identityForFile(fileId)!.transportDurationMs, isNull);
      expect(store.identityForToken(token)!.canResume, isTrue);
    });

    test('a positive duration repairs a legacy zero in memory', () async {
      // The merge treats `0` as unknown and takes the known side. This is the
      // in-memory counterpart of the load normalization above; it is only
      // reachable through a direct `record`, because every controller write
      // normalizes `0` before it reaches the store.
      final store = newStore();
      await store.load();
      final token = 1700000000551;
      final fileId = _fileIdAt(_at(2));
      store.record(
        _identity(
          token: token,
          fileId: fileId,
          startedAt: _at(0),
          updatedAt: _at(1),
          transportDurationMs: 0,
        ),
      );
      expect(store.record(
        _identity(
          token: token,
          fileId: fileId,
          startedAt: _at(0),
          updatedAt: _at(2),
          transportDurationMs: 41,
        ),
      ), isTrue);
      expect(
        store.identityForToken(token)!.transportDurationMs,
        41,
        reason: 'a known duration replaces the legacy zero',
      );
      await store.flush();
    });

    test('load folds duplicate rows for one token into one terminal entry',
        () async {
      final token = 1700000000600;
      final start = _at(0);
      final fileId = _fileIdAt(start.add(const Duration(seconds: 1)));
      final liveRow = _identity(
        token: token,
        fileId: fileId,
        phase: TakePhase.live,
        startedAt: start,
        updatedAt: _at(2),
      );
      final finalRow = _identity(
        token: token,
        fileId: fileId,
        phase: TakePhase.finalized,
        startedAt: start.add(const Duration(seconds: 3)),
        updatedAt: _at(10),
        exactPath: '/tmp/exports/42.opus',
      );
      await journal.parent.create(recursive: true);
      await journal.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': TakeIdentityStore.schemaVersion,
          'lastIssuedToken': token,
          'lastDeviceToken': -5,
          'takes': [liveRow.toJson(), finalRow.toJson()],
        }),
        flush: true,
      );
      final store = newStore();
      await store.load();
      expect(store.loadFailed, isFalse);
      final rows = store.takes.where((take) => take.token == token).toList();
      expect(rows, hasLength(1), reason: 'one session, one journal row');
      expect(rows.single.phase, TakePhase.finalized);
      expect(rows.single.exactPath, '/tmp/exports/42.opus');
      expect(rows.single.canResume, isFalse);
      expect(store.latestResumableAppTake(), isNull);
      expect(store.identityForFile(fileId)!.phase, TakePhase.finalized);
    });

    // A start issues/mints tokens and journals its first take before the
    // journal finished loading: `_scheduleWrite` is a no-op until then, so
    // that state only lives in memory. Loading an older on-disk generation
    // must adopt it instead of rolling it back — the reserved token would be
    // re-issued after a restart and the in-flight take would vanish.

    test('a token reserved before load is never lowered', () async {
      await journal.parent.create(recursive: true);
      await journal.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': TakeIdentityStore.schemaVersion,
          'lastIssuedToken': 100,
          'lastDeviceToken': -3,
          'takes': <dynamic>[],
        }),
        flush: true,
      );
      final store = newStore();
      // Before `load`: the reservation cannot be written yet.
      store.noteIssuedToken(5000);
      store.noteDeviceToken(-9);

      await store.load();
      expect(store.loadFailed, isFalse);
      expect(
        store.lastIssuedToken,
        greaterThanOrEqualTo(5000),
        reason: 'the on-disk reservation is older than the in-memory one',
      );
      expect(store.lastDeviceToken, lessThanOrEqualTo(-9));

      await store.flush();
      final restarted = newStore();
      await restarted.load();
      expect(
        restarted.lastIssuedToken,
        greaterThanOrEqualTo(5000),
        reason: 'the pre-load reservation must reach the disk',
      );
      expect(
        restarted.lastDeviceToken,
        lessThanOrEqualTo(-9),
        reason: 'a device token must never move backwards on a restart',
      );
    });

    test('a record made before load survives and is persisted', () async {
      final diskRow = _identity(token: 1700000000001, fileId: 7);
      await journal.parent.create(recursive: true);
      await journal.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': TakeIdentityStore.schemaVersion,
          'lastIssuedToken': 1700000000001,
          'lastDeviceToken': 0,
          'takes': [diskRow.toJson()],
        }),
        flush: true,
      );

      final store = newStore();
      final early = _identity(token: 700, fileId: 42);
      expect(store.record(early), isTrue);

      await store.load();
      expect(store.loadFailed, isFalse);
      expect(
        store.identityForToken(700),
        isNotNull,
        reason: 'the pre-load take must not be dropped by the merge',
      );
      expect(store.identityForFile(42), isNotNull);
      expect(
        store.identityForFile(7),
        isNotNull,
        reason: 'the on-disk generation is kept as well',
      );

      await store.flush();
      final restarted = newStore();
      await restarted.load();
      expect(restarted.identityForToken(700), isNotNull);
      expect(restarted.identityForFile(42), isNotNull);
      expect(restarted.identityForFile(7), isNotNull);
    });

    test('a pre-load terminal record is not rolled back by a live row',
        () async {
      const token = 800;
      final liveRow = _identity(
        token: token,
        fileId: 43,
        phase: TakePhase.live,
        updatedAt: _at(1),
      );
      await journal.parent.create(recursive: true);
      await journal.writeAsString(
        jsonEncode(<String, dynamic>{
          'version': TakeIdentityStore.schemaVersion,
          'lastIssuedToken': 0,
          'lastDeviceToken': 0,
          'takes': [liveRow.toJson()],
        }),
        flush: true,
      );

      final store = newStore();
      store.record(
        _identity(
          token: token,
          fileId: 43,
          phase: TakePhase.finalized,
          updatedAt: _at(5),
        ),
      );
      await store.load();

      expect(
        store.identityForToken(token)!.phase,
        TakePhase.finalized,
        reason: 'the phase only moves forward across the merge',
      );
      expect(store.identityForToken(token)!.canResume, isFalse);
      expect(store.latestResumableAppTake(), isNull);
    });

    test('a damaged journal is never overwritten by a pre-load record',
        () async {
      const damaged = '{ this is not json';
      await journal.parent.create(recursive: true);
      await journal.writeAsString(damaged, flush: true);

      final store = newStore();
      store.record(_identity(token: 900, fileId: 44));
      await store.load();
      expect(store.loadFailed, isTrue);

      // A fail-closed load must not schedule a repair write: the damaged bytes
      // are the only remaining evidence about the journal.
      await store.flush();
      expect(await journal.readAsString(), damaged);
      expect(
        await File('${journal.path}.bak').exists(),
        isFalse,
        reason: 'a failed load must not create a backup generation either',
      );
    });
  });
}
