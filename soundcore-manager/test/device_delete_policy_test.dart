import 'package:anker_recorder/state/device_delete_policy.dart';
import 'package:flutter_test/flutter_test.dart';

/// Baseline where every fact is confirmed. Each test flips exactly the fact it
/// exercises, so a `drop`/`hold` result is attributable to that change.
DeviceDeleteFacts _facts({
  bool autoDeleteEnabled = true,
  bool hasAppTake = true,
  bool appStopRequested = true,
  bool takePaused = false,
  bool takeInterrupted = false,
  int? takeFileId = 42,
  int? finalFileId = 42,
  int bytesReceived = 9600,
  int sequenceGaps = 0,
  bool resumedSession = false,
  bool integritySuspect = false,
  bool opusExists = true,
  int opusLength = 9600,
  int? devicePayloadBytes = 9600,
  bool currentlyRecording = false,
  bool realtimeActive = false,
  bool fileIdWasPreExisting = false,
  bool identityUnproven = false,
}) {
  return DeviceDeleteFacts(
    autoDeleteEnabled: autoDeleteEnabled,
    hasAppTake: hasAppTake,
    appStopRequested: appStopRequested,
    takePaused: takePaused,
    takeInterrupted: takeInterrupted,
    takeFileId: takeFileId,
    finalFileId: finalFileId,
    bytesReceived: bytesReceived,
    sequenceGaps: sequenceGaps,
    resumedSession: resumedSession,
    integritySuspect: integritySuspect,
    opusExists: opusExists,
    opusLength: opusLength,
    devicePayloadBytes: devicePayloadBytes,
    currentlyRecording: currentlyRecording,
    realtimeActive: realtimeActive,
    fileIdWasPreExisting: fileIdWasPreExisting,
    identityUnproven: identityUnproven,
  );
}

void main() {
  const policy = DeviceDeletePolicy();

  group('all facts confirmed', () {
    test('returns delete only when every guard passes', () {
      final facts = _facts();
      expect(policy.decide(facts), DeleteDecision.delete);
      expect(policy.canDelete(facts), isTrue);
      expect(policy.shouldEnqueue(facts), isTrue);
    });
  });

  group('ownership gates', () {
    test('autoDelete disabled -> drop', () {
      final facts = _facts(autoDeleteEnabled: false);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
    });

    test('no App take token -> drop', () {
      final facts = _facts(hasAppTake: false);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.canDelete(facts), isFalse);
    });

    test('App stop never requested -> drop (device key stop)', () {
      // A device-key stop finalizes the file without setting this flag.
      final facts = _facts(appStopRequested: false);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
    });

    test('paused take -> drop', () {
      final facts = _facts(takePaused: true);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
    });

    test('interrupted take -> drop', () {
      final facts = _facts(takeInterrupted: true);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
    });

    test('null take/final fileId -> drop', () {
      expect(
        policy.decide(_facts(takeFileId: null, finalFileId: null)),
        DeleteDecision.drop,
      );
      expect(policy.decide(_facts(takeFileId: null)), DeleteDecision.drop);
      expect(policy.decide(_facts(finalFileId: null)), DeleteDecision.drop);
    });

    test('zero (or negative) fileId -> drop', () {
      expect(
        policy.decide(_facts(takeFileId: 0, finalFileId: 0)),
        DeleteDecision.drop,
      );
      expect(
        policy.decide(_facts(takeFileId: -1, finalFileId: -1)),
        DeleteDecision.drop,
      );
    });

    test('final fileId does not match the App take -> drop', () {
      final facts = _facts(takeFileId: 42, finalFileId: 43);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
    });

    test('a reused/pre-start file id -> drop', () {
      // The post-start 1A06 named an id that existed before the App start: the
      // id may be reused, so the device file is never this take's own audio.
      final facts = _facts(fileIdWasPreExisting: true);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
      expect(policy.canDelete(facts), isFalse);
    });

    test('an unprovable take identity -> drop', () {
      // Missing/damaged journal or a device-clock mismatch: every byte check
      // may pass while ownership is still a guess.
      final facts = _facts(identityUnproven: true);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
      expect(policy.canDelete(facts), isFalse);
    });
  });

  group('local completeness', () {
    test('bytesReceived <= 0 -> drop', () {
      expect(
        policy.decide(_facts(bytesReceived: 0, opusLength: 0)),
        DeleteDecision.drop,
      );
      expect(
        policy.decide(_facts(bytesReceived: -1, opusLength: -1)),
        DeleteDecision.drop,
      );
    });

    test('sequenceGaps > 0 -> drop', () {
      final facts = _facts(sequenceGaps: 1);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.canDelete(facts), isFalse);
    });

    test('resumedSession -> drop', () {
      final facts = _facts(resumedSession: true);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.canDelete(facts), isFalse);
    });

    test('integritySuspect -> drop (local copy is not a proven take)', () {
      final facts = _facts(integritySuspect: true);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
      expect(policy.canDelete(facts), isFalse);
    });

    test('takeover-started clean session -> drop even with exact bytes', () {
      // A takeover-started session is always `integritySuspect` (design item
      // 10). Byte-exact local length plus a matching manifest is not proof
      // that the local mirror is the device's one contiguous take.
      final facts = _facts(integritySuspect: true);
      expect(facts.bytesReceived, facts.opusLength);
      expect(facts.devicePayloadBytes, facts.opusLength);
      expect(policy.decide(facts), DeleteDecision.drop);
    });

    test('missing local .opus -> drop', () {
      final facts = _facts(opusExists: false);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.shouldEnqueue(facts), isFalse);
    });

    test('opusLength != bytesReceived -> drop', () {
      expect(policy.decide(_facts(opusLength: 9599)), DeleteDecision.drop);
      expect(
        policy.decide(_facts(opusLength: 9601, devicePayloadBytes: 9601)),
        DeleteDecision.drop,
      );
    });
  });

  group('device busy', () {
    test('currentlyRecording -> hold', () {
      final facts = _facts(currentlyRecording: true);
      expect(policy.decide(facts), DeleteDecision.hold);
      expect(policy.shouldEnqueue(facts), isTrue);
      expect(policy.canDelete(facts), isFalse);
    });

    test('realtimeActive -> hold', () {
      final facts = _facts(realtimeActive: true);
      expect(policy.decide(facts), DeleteDecision.hold);
      expect(policy.shouldEnqueue(facts), isTrue);
      expect(policy.canDelete(facts), isFalse);
    });

    test('busy wins over a manifest mismatch (hold, not drop)', () {
      final facts = _facts(
        currentlyRecording: true,
        realtimeActive: true,
        devicePayloadBytes: 1,
      );
      expect(policy.decide(facts), DeleteDecision.hold);
    });
  });

  group('device manifest entry', () {
    test('missing entry -> hold, candidate kept for retry', () {
      final facts = _facts(devicePayloadBytes: null);
      expect(policy.decide(facts), DeleteDecision.hold);
      expect(policy.shouldEnqueue(facts), isTrue);
      expect(policy.canDelete(facts), isFalse);
    });

    test('payloadBytes != opusLength -> drop (device file kept)', () {
      expect(
        policy.decide(_facts(devicePayloadBytes: 9599)),
        DeleteDecision.drop,
      );
      expect(
        policy.decide(_facts(devicePayloadBytes: 9601)),
        DeleteDecision.drop,
      );
    });

    test('payloadBytes == opusLength -> delete', () {
      expect(
        policy.decide(_facts(devicePayloadBytes: 9600)),
        DeleteDecision.delete,
      );
    });
  });

  group('offline completion for the device finalize tail', () {
    // Measured on D3200: the device appends 12 Opus frames (1,920 B) at
    // finalize that the realtime stream never carries. The mirror is exact for
    // the live audio, so the policy may ask for one full pull before deleting.
    DeviceDeleteFacts tailFacts({
      int opusLength = 9600,
      int manifestBytes = 11520,
    }) => _facts(opusLength: opusLength, devicePayloadBytes: manifestBytes);

    test('short only by the finalize tail -> completion requested', () {
      final facts = tailFacts();
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.needsOfflineCompletion(facts), isTrue);
    });

    test('exact match -> no completion (already deletable)', () {
      final facts = _facts();
      expect(policy.decide(facts), DeleteDecision.delete);
      expect(policy.needsOfflineCompletion(facts), isFalse);
    });

    test('local copy longer than manifest -> never completion', () {
      // Corruption/resume, not a missing tail. Pulling would only hide it.
      final facts = _facts(opusLength: 11520, devicePayloadBytes: 9600);
      expect(policy.needsOfflineCompletion(facts), isFalse);
    });

    test('local copy not byte-exact for its stream -> no completion', () {
      final facts = tailFacts(opusLength: 9599);
      expect(policy.decide(facts), DeleteDecision.drop);
      expect(policy.needsOfflineCompletion(facts), isFalse);
    });

    test('missing manifest -> hold, never completion', () {
      final facts = _facts(opusLength: 9600, devicePayloadBytes: null);
      expect(policy.decide(facts), DeleteDecision.hold);
      expect(policy.needsOfflineCompletion(facts), isFalse);
    });

    test('zero/negative manifest -> no completion', () {
      expect(
        policy.needsOfflineCompletion(
          _facts(opusLength: 9600, devicePayloadBytes: 0),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(opusLength: 9600, devicePayloadBytes: -1),
        ),
        isFalse,
      );
    });

    test('ownership gates still block completion', () {
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            autoDeleteEnabled: false,
          ),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            hasAppTake: false,
          ),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            appStopRequested: false,
          ),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(opusLength: 9600, devicePayloadBytes: 11520, takePaused: true),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            takeInterrupted: true,
          ),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            takeFileId: 42,
            finalFileId: 43,
          ),
        ),
        isFalse,
      );
    });

    test('integrity gates still block completion', () {
      expect(
        policy.needsOfflineCompletion(
          _facts(opusLength: 9600, devicePayloadBytes: 11520, sequenceGaps: 1),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            resumedSession: true,
          ),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            integritySuspect: true,
          ),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(
            opusLength: 9600,
            devicePayloadBytes: 11520,
            opusExists: false,
          ),
        ),
        isFalse,
      );
      expect(
        policy.needsOfflineCompletion(
          _facts(opusLength: 0, bytesReceived: 0, devicePayloadBytes: 11520),
        ),
        isFalse,
      );
    });
  });

  group('idempotence and pre-delete re-check', () {
    test('repeated decisions on the same facts are idempotent', () {
      // Enqueueing the same fileId again must not change the outcome; the
      // single-entry dedup itself is the controller's `putIfAbsent` on fileId.
      final facts = _facts(devicePayloadBytes: null);
      for (var i = 0; i < 3; i++) {
        expect(policy.decide(facts), DeleteDecision.hold);
        expect(policy.shouldEnqueue(facts), isTrue);
        expect(policy.canDelete(facts), isFalse);
      }
      final confirmed = _facts();
      for (var i = 0; i < 3; i++) {
        expect(policy.decide(confirmed), DeleteDecision.delete);
      }
    });

    test('re-check before delete downgrades a stale candidate', () {
      // The candidate was confirmed earlier...
      expect(policy.canDelete(_facts()), isTrue);
      // ...but recording restarted before the flush ran -> hold.
      expect(
        policy.decide(_facts(currentlyRecording: true)),
        DeleteDecision.hold,
      );
      // ...or the device manifest changed -> drop, device file kept.
      expect(policy.decide(_facts(devicePayloadBytes: 1)), DeleteDecision.drop);
      // ...or the local copy changed size -> drop.
      expect(policy.decide(_facts(opusLength: 1)), DeleteDecision.drop);
    });
  });

  group('helper consistency', () {
    final matrix = <DeviceDeleteFacts>[
      _facts(),
      _facts(autoDeleteEnabled: false),
      _facts(hasAppTake: false),
      _facts(appStopRequested: false),
      _facts(takePaused: true),
      _facts(takeInterrupted: true),
      _facts(takeFileId: null, finalFileId: null),
      _facts(takeFileId: 0, finalFileId: 0),
      _facts(finalFileId: 7),
      _facts(bytesReceived: 0, opusLength: 0),
      _facts(sequenceGaps: 1),
      _facts(resumedSession: true),
      _facts(integritySuspect: true),
      _facts(opusExists: false),
      _facts(opusLength: 9599),
      _facts(currentlyRecording: true),
      _facts(realtimeActive: true),
      _facts(devicePayloadBytes: null),
      _facts(devicePayloadBytes: 1),
    ];

    test('matrix exercises delete, hold and drop', () {
      final decisions = matrix.map(policy.decide).toSet();
      expect(decisions, containsAll(DeleteDecision.values));
    });

    test('shouldEnqueue == (decide != drop) and canDelete implies enqueue', () {
      for (final facts in matrix) {
        final decision = policy.decide(facts);
        expect(policy.shouldEnqueue(facts), decision != DeleteDecision.drop);
        expect(policy.canDelete(facts), decision == DeleteDecision.delete);
        if (policy.canDelete(facts)) {
          expect(policy.shouldEnqueue(facts), isTrue);
        }
      }
    });
  });
}
