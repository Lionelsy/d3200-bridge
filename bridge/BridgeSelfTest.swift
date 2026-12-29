import Foundation

var selfTestFailures = 0

func expect(_ condition: Bool, _ label: String) {
    if condition {
        print("PASS \(label)")
    } else {
        print("FAIL \(label)")
        selfTestFailures += 1
    }
}

func closeEnough(_ value: TimeInterval?, _ expected: TimeInterval) -> Bool {
    guard let value else { return false }
    return abs(value - expected) < 1e-6
}

/// Offline self-test for the policy/decision code. It never touches CoreAudio,
/// so it also runs on machines without the soundcore Work virtual microphone
/// installed.
func runSelfTest() -> Bool {
    selfTestFailures = 0
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

    // --- RestartPolicy: backoff ladder, shutdown gate, exit threshold ---
    var policy = RestartPolicy()
    expect(policy.canAttempt(now: t0, shuttingDown: false), "policy allows first attempt")
    expect(!policy.canAttempt(now: t0, shuttingDown: true), "policy blocks while shutting down")
    expect(!policy.recordFailure(now: t0), "policy retries after failure 1")
    expect(
        closeEnough(policy.nextAttemptAt.map { $0.timeIntervalSince(t0) }, 0.5),
        "policy delay after failure 1 is 0.5s"
    )
    expect(
        !policy.canAttempt(now: t0.addingTimeInterval(0.49), shuttingDown: false),
        "policy blocks before 0.5s"
    )
    expect(
        policy.canAttempt(now: t0.addingTimeInterval(0.5), shuttingDown: false),
        "policy allows at 0.5s"
    )

    let t1 = t0.addingTimeInterval(10)
    expect(!policy.recordFailure(now: t1), "policy retries after failure 2")
    expect(
        closeEnough(policy.nextAttemptAt.map { $0.timeIntervalSince(t1) }, 1.0),
        "policy delay after failure 2 is 1.0s"
    )
    let t2 = t0.addingTimeInterval(20)
    expect(!policy.recordFailure(now: t2), "policy retries after failure 3")
    expect(
        closeEnough(policy.nextAttemptAt.map { $0.timeIntervalSince(t2) }, 2.0),
        "policy delay after failure 3 is 2.0s"
    )
    let t3 = t0.addingTimeInterval(30)
    expect(!policy.recordFailure(now: t3), "policy retries after failure 4")
    expect(
        closeEnough(policy.nextAttemptAt.map { $0.timeIntervalSince(t3) }, 2.0),
        "policy delay after failure 4 is 2.0s"
    )
    expect(
        policy.recordFailure(now: t0.addingTimeInterval(40)),
        "policy exits after failure 5"
    )
    policy.resetAfterSuccess()
    expect(
        policy.consecutiveFailures == 0 && policy.nextAttemptAt == nil,
        "policy success clears failure state"
    )
    expect(
        policy.canAttempt(now: t0, shuttingDown: false),
        "policy success allows immediate attempt"
    )

    // --- QueueDecision: sustained >320ms must reach the verify branch ---
    var queue = QueueDecision()
    var verdict = queue.evaluate(now: t0, queueMs: 400, dropStillOutstanding: false)
    expect(verdict.action == .none && !verdict.verified, "queue first high tick waits")
    verdict = queue.evaluate(now: t0 + 1, queueMs: 400, dropStillOutstanding: false)
    expect(verdict.action == .drop, "queue second high tick drops")
    verdict = queue.evaluate(now: t0 + 2, queueMs: 400, dropStillOutstanding: false)
    expect(verdict.action == .none, "queue does not re-drop before verify")
    expect(queue.verifyAt != nil, "queue keeps verify deadline across high ticks")
    verdict = queue.evaluate(now: t0 + 3, queueMs: 400, dropStillOutstanding: false)
    expect(verdict.action == .restart && verdict.verified, "sustained backlog reaches verify and restarts")

    // Verify passes when the queue recovered, but preserves drop history so a
    // second drop inside the 30 s window escalates to a restart instead of
    // looping cheap drops forever. Only 60 s sustained <200 ms or a restart
    // clears drop history.
    queue = QueueDecision()
    _ = queue.evaluate(now: t0, queueMs: 400, dropStillOutstanding: false)
    _ = queue.evaluate(now: t0 + 1, queueMs: 400, dropStillOutstanding: false)
    verdict = queue.evaluate(now: t0 + 3, queueMs: 150, dropStillOutstanding: false)
    expect(verdict.action == .none && verdict.verified, "queue verify passes after recovery")
    expect(
        queue.dropsSinceRestart == 1 && queue.lastDropAt == t0 + 1,
        "successful verify preserves drop history for repeat-drop escalation"
    )

    // End-to-end repeat-drop escalation: a second backlog 10 s after a passing
    // verify must escalate straight to `.restart`.
    verdict = queue.evaluate(now: t0 + 13, queueMs: 400, dropStillOutstanding: false)
    expect(verdict.action == .none && !verdict.verified, "repeat-drop first high tick waits")
    verdict = queue.evaluate(now: t0 + 14, queueMs: 400, dropStillOutstanding: false)
    expect(
        verdict.action == .restart && !verdict.verified,
        "second drop 10s after passing verify escalates to restart"
    )

    // Continuous healthy depth for 60 s clears drop history end-to-end so a
    // later drop does not escalate.
    var recoveredQueue = QueueDecision()
    _ = recoveredQueue.evaluate(now: t0, queueMs: 400, dropStillOutstanding: false)
    _ = recoveredQueue.evaluate(now: t0 + 1, queueMs: 400, dropStillOutstanding: false)
    verdict = recoveredQueue.evaluate(now: t0 + 3, queueMs: 150, dropStillOutstanding: false)
    expect(
        verdict.action == .none && verdict.verified && recoveredQueue.dropsSinceRestart == 1,
        "healthy verify keeps drop count until 60s low window completes"
    )
    verdict = recoveredQueue.evaluate(now: t0 + 64, queueMs: 150, dropStillOutstanding: false)
    expect(
        verdict.action == .none && recoveredQueue.dropsSinceRestart == 0 && recoveredQueue.lastDropAt == nil,
        "60s sustained healthy depth clears drop history end-to-end"
    )
    _ = recoveredQueue.evaluate(now: t0 + 65, queueMs: 400, dropStillOutstanding: false)
    verdict = recoveredQueue.evaluate(now: t0 + 66, queueMs: 400, dropStillOutstanding: false)
    expect(verdict.action == .drop, "drop after 60s healthy recovery drops without escalating")

    // Dropped buffers still outstanding at verify force a restart even with a
    // healthy queue reading.
    queue = QueueDecision()
    _ = queue.evaluate(now: t0, queueMs: 400, dropStillOutstanding: false)
    _ = queue.evaluate(now: t0 + 1, queueMs: 400, dropStillOutstanding: false)
    verdict = queue.evaluate(now: t0 + 3, queueMs: 150, dropStillOutstanding: true)
    expect(verdict.action == .restart, "outstanding drop buffers force restart at verify")

    // Second drop inside the 30 s window escalates; outside it does not.
    expect(
        QueueDecision.escalatesDrop(now: t0 + 10, lastDropAt: t0, dropsSinceRestart: 1),
        "second drop within 30s escalates"
    )
    expect(
        !QueueDecision.escalatesDrop(now: t0 + 40, lastDropAt: t0, dropsSinceRestart: 1),
        "drop 40s later does not escalate"
    )

    // Continuous healthy depth for 60 s clears the drop history.
    expect(
        QueueDecision.clearsDropHistory(now: t0 + 61, lowSince: t0),
        "60s below 200ms clears drop escalation"
    )
    expect(
        !QueueDecision.clearsDropHistory(now: t0 + 59, lowSince: t0),
        "59s below 200ms keeps drop escalation"
    )

    var resetQueue = QueueDecision()
    _ = resetQueue.evaluate(now: t0, queueMs: 400, dropStillOutstanding: false)
    _ = resetQueue.evaluate(now: t0 + 1, queueMs: 400, dropStillOutstanding: false)
    resetQueue.noteRestartSuccess()
    expect(
        resetQueue.highQueueChecks == 0 &&
            resetQueue.verifyAt == nil &&
            resetQueue.lastDropAt == nil &&
            resetQueue.dropsSinceRestart == 0,
        "restart success clears queue decision state"
    )

    // --- BufferGenerationTracker: drop/verify/restart handling ---
    var tracker = BufferGenerationTracker()
    let firstGeneration = tracker.schedule()
    _ = tracker.schedule()
    expect(tracker.outstandingCount == 2, "generation tracker counts scheduled buffers")
    let dropped = tracker.drop()
    expect(
        dropped == firstGeneration && tracker.currentGeneration == firstGeneration + 1,
        "drop starts a new generation"
    )
    expect(tracker.hasOutstandingDropped(), "drop generation has outstanding buffers")
    tracker.complete(firstGeneration)
    expect(tracker.hasOutstandingDropped(), "one completion is not enough")
    tracker.complete(firstGeneration)
    expect(!tracker.hasOutstandingDropped(), "all completions clear dropped buffers")
    tracker.clearDroppedMarker()
    let secondGeneration = tracker.schedule()
    tracker.restartSucceeded()
    expect(
        tracker.currentGeneration == secondGeneration + 1 && tracker.outstandingCount == 0,
        "restart clears generation state"
    )
    tracker.complete(secondGeneration)
    expect(tracker.outstandingCount == 0, "stale completion after restart is ignored")

    // --- canArmNoHear: permission/binding/delivery gate ---
    expect(
        canArmNoHear(permission: .authorized, monitorBound: true, everDelivered: true) == .allowed,
        "no-hear arms when permission, binding and delivery are all present"
    )
    expect(
        canArmNoHear(permission: .notDetermined, monitorBound: true, everDelivered: true) == .permissionUndetermined,
        "no-hear waits for undetermined permission"
    )
    expect(
        canArmNoHear(permission: .denied, monitorBound: true, everDelivered: true) == .permissionDenied,
        "no-hear refuses denied permission"
    )
    expect(
        canArmNoHear(permission: .restricted, monitorBound: true, everDelivered: true) == .permissionDenied,
        "no-hear refuses restricted permission"
    )
    expect(
        canArmNoHear(permission: .authorized, monitorBound: false, everDelivered: true) == .monitorNotBound,
        "no-hear waits for monitor binding"
    )
    expect(
        canArmNoHear(permission: .authorized, monitorBound: true, everDelivered: false) == .waitingForTap,
        "no-hear waits for the first tap delivery"
    )

    // --- noHearShouldFire: a new loud run after silence gets fresh grace ---
    // The monitor is armed (lastHeardAt) seconds before the first tone; the
    // tone's first loud chunk must not be judged against that arm time.
    let heardAtArm = t0
    let loudRunStart = t0.addingTimeInterval(3.0)
    expect(
        !noHearShouldFire(
            now: loudRunStart.addingTimeInterval(0.095),
            lastHeardAt: heardAtArm,
            lastLoudOutAt: loudRunStart.addingTimeInterval(0.095),
            loudRunStartAt: loudRunStart
        ),
        "no-hear stays quiet 95 ms into a loud run after 3 s of silence"
    )
    expect(
        noHearShouldFire(
            now: loudRunStart.addingTimeInterval(2.0),
            lastHeardAt: heardAtArm,
            lastLoudOutAt: loudRunStart.addingTimeInterval(1.98),
            loudRunStartAt: loudRunStart
        ),
        "no-hear fires after 2 s of loud output with no readback"
    )

    let heardRecently = t0.addingTimeInterval(6.0)
    expect(
        !noHearShouldFire(
            now: heardRecently,
            lastHeardAt: heardRecently.addingTimeInterval(-0.3),
            lastLoudOutAt: heardRecently.addingTimeInterval(-0.02),
            loudRunStartAt: heardRecently.addingTimeInterval(-3.0)
        ),
        "no-hear stays quiet after a recent readback"
    )
    expect(
        !noHearShouldFire(
            now: heardRecently,
            lastHeardAt: heardRecently.addingTimeInterval(-5.0),
            lastLoudOutAt: heardRecently.addingTimeInterval(-2.0),
            loudRunStartAt: heardRecently.addingTimeInterval(-6.0)
        ),
        "no-hear does not fire when the output itself is quiet"
    )
    // A device that dies mid-run must still trip the watchdog: lastHeardAt is
    // later than the run start, so the grace is measured from the last readback.
    expect(
        noHearShouldFire(
            now: heardRecently,
            lastHeardAt: heardRecently.addingTimeInterval(-1.6),
            lastLoudOutAt: heardRecently.addingTimeInterval(-0.02),
            loudRunStartAt: heardRecently.addingTimeInterval(-4.0)
        ),
        "no-hear still fires 1.6 s after the last readback mid-run"
    )

    // --- isValidMonitorFormat: installTap must never see a dead format ---
    expect(
        isValidMonitorFormat(sampleRate: 48000, channelCount: 1),
        "monitor format accepts mono 48 kHz"
    )
    expect(
        isValidMonitorFormat(sampleRate: 44100, channelCount: 2),
        "monitor format accepts stereo 44.1 kHz"
    )
    expect(
        !isValidMonitorFormat(sampleRate: 0, channelCount: 1),
        "monitor format rejects a zero sample rate"
    )
    expect(
        !isValidMonitorFormat(sampleRate: 48000, channelCount: 0),
        "monitor format rejects a zero channel count"
    )
    expect(
        !isValidMonitorFormat(sampleRate: .nan, channelCount: 2),
        "monitor format rejects a NaN sample rate"
    )
    expect(
        !isValidMonitorFormat(sampleRate: -48000, channelCount: 2),
        "monitor format rejects a negative sample rate"
    )
    expect(
        !isValidMonitorFormat(sampleRate: .infinity, channelCount: 2),
        "monitor format rejects an infinite sample rate"
    )
    expect(
        !isValidMonitorFormat(sampleRate: 48000, channelCount: -1),
        "monitor format rejects a negative channel count"
    )

    // --- MonitorSleepState: default off, 20 s boundary, guards, fuse ---
    let uptime0: TimeInterval = 10_000
    var disabledSleeper = MonitorSleepState(enabled: false)
    expect(
        !disabledSleeper.shouldSleep(
            now: uptime0 + 1000,
            lastAudioAt: uptime0,
            monitorHealthy: true,
            outputEngineRunning: true,
            pendingFrames: 0,
            inputConnected: true
        ),
        "idle sleep stays off without the flag"
    )
    expect(
        disabledSleeper.requestWake(now: uptime0) == .none,
        "a disabled sleeper ignores wake requests"
    )
    expect(
        !disabledSleeper.beginSelfCheck(now: uptime0),
        "a disabled sleeper never self-checks"
    )

    func sleepDecision(
        _ state: inout MonitorSleepState,
        at offset: TimeInterval,
        monitorHealthy: Bool = true,
        outputEngineRunning: Bool = true,
        pendingFrames: Int64 = 0,
        inputConnected: Bool = true
    ) -> Bool {
        state.shouldSleep(
            now: uptime0 + offset,
            lastAudioAt: uptime0,
            monitorHealthy: monitorHealthy,
            outputEngineRunning: outputEngineRunning,
            pendingFrames: pendingFrames,
            inputConnected: inputConnected
        )
    }

    var idleSleeper = MonitorSleepState(enabled: true)
    expect(
        !sleepDecision(&idleSleeper, at: 19.9),
        "the monitor stays awake 19.9 s into an idle stream"
    )
    expect(
        sleepDecision(&idleSleeper, at: 20.0),
        "the monitor sleeps at the 20 s boundary"
    )
    expect(
        idleSleeper.mode == .sleeping,
        "the sleep verdict moves the state machine to sleeping"
    )
    expect(
        !sleepDecision(&idleSleeper, at: 25.0),
        "a sleeping monitor does not sleep twice"
    )
    expect(
        idleSleeper.requestWake(now: uptime0 + 25) == .startMonitor,
        "a sleeping monitor requests a start on wake"
    )
    expect(
        idleSleeper.mode == .waking,
        "the wake request moves the state machine to waking"
    )
    expect(
        idleSleeper.requestWake(now: uptime0 + 25.1) == .none,
        "a second chunk does not start a second wake"
    )
    expect(
        !idleSleeper.wakeTimedOut(now: uptime0 + 26.9),
        "a wake is not timed out before its bound"
    )
    expect(
        idleSleeper.wakeTimedOut(now: uptime0 + 27.0),
        "a wake is timed out at its bound"
    )
    idleSleeper.finishWake(succeeded: true)
    expect(
        idleSleeper.mode == .awake && !idleSleeper.fused,
        "a successful wake returns to awake"
    )

    var guardedSleeper = MonitorSleepState(enabled: true)
    expect(
        !sleepDecision(&guardedSleeper, at: 100, monitorHealthy: false),
        "no sleep without a delivered monitor arm"
    )
    expect(
        !sleepDecision(&guardedSleeper, at: 100, outputEngineRunning: false),
        "no sleep while the output engine is stopped"
    )
    expect(
        !sleepDecision(&guardedSleeper, at: 100, pendingFrames: 4800),
        "no sleep with audio frames still queued"
    )
    expect(
        !sleepDecision(&guardedSleeper, at: 100, inputConnected: false),
        "no sleep without a live input source"
    )
    expect(
        sleepDecision(&guardedSleeper, at: 100),
        "the monitor sleeps once every gate is open"
    )

    var fusedSleeper = MonitorSleepState(enabled: true)
    expect(
        sleepDecision(&fusedSleeper, at: 20.0),
        "an enabled sleeper sleeps at the boundary"
    )
    expect(
        fusedSleeper.requestWake(now: uptime0 + 20) == .startMonitor,
        "the sleeping session requests one start"
    )
    fusedSleeper.finishWake(succeeded: false)
    expect(
        fusedSleeper.fused && fusedSleeper.mode == .awake,
        "a failed wake fuses the state machine back to awake"
    )
    expect(
        !sleepDecision(&fusedSleeper, at: 10_000),
        "a fused session never sleeps again"
    )
    expect(
        fusedSleeper.requestWake(now: uptime0 + 10_000) == .none,
        "a fused session ignores wake requests"
    )

    var checkingSleeper = MonitorSleepState(enabled: true)
    expect(
        !checkingSleeper.beginSelfCheck(now: uptime0),
        "a self-check only starts from sleeping"
    )
    _ = sleepDecision(&checkingSleeper, at: 20)
    expect(
        checkingSleeper.beginSelfCheck(now: uptime0 + 20),
        "a sleeping monitor can run one self-check"
    )
    expect(
        checkingSleeper.mode == .selfChecking,
        "the self-check state is entered"
    )
    expect(
        checkingSleeper.requestWake(now: uptime0 + 20.5) == .leaveSelfCheck,
        "audio during a self-check leaves the window"
    )
    expect(
        checkingSleeper.mode == .awake,
        "leaving a self-check returns to awake"
    )

    var checkingOk = MonitorSleepState(enabled: true)
    _ = sleepDecision(&checkingOk, at: 20)
    _ = checkingOk.beginSelfCheck(now: uptime0 + 20)
    expect(
        checkingOk.finishSelfCheck(
            tapDelivered: true,
            now: uptime0 + 20.5,
            lastAudioAt: uptime0
        ),
        "a delivered self-check goes back to sleep"
    )
    expect(
        checkingOk.mode == .sleeping,
        "the state machine returns to sleeping"
    )

    var checkingBusy = MonitorSleepState(enabled: true)
    _ = sleepDecision(&checkingBusy, at: 20)
    _ = checkingBusy.beginSelfCheck(now: uptime0 + 20)
    expect(
        !checkingBusy.finishSelfCheck(
            tapDelivered: true,
            now: uptime0 + 25,
            lastAudioAt: uptime0 + 24
        ),
        "a delivered self-check stays awake when audio arrived"
    )

    var checkingDead = MonitorSleepState(enabled: true)
    _ = sleepDecision(&checkingDead, at: 20)
    _ = checkingDead.beginSelfCheck(now: uptime0 + 20)
    expect(
        !checkingDead.finishSelfCheck(
            tapDelivered: false,
            now: uptime0 + 21,
            lastAudioAt: uptime0
        ),
        "a self-check without delivery does not sleep again"
    )
    expect(
        checkingDead.fused,
        "a self-check without delivery fuses the session"
    )

    var checkingAborted = MonitorSleepState(enabled: true)
    _ = sleepDecision(&checkingAborted, at: 20)
    _ = checkingAborted.beginSelfCheck(now: uptime0 + 20)
    checkingAborted.abortSelfCheck()
    expect(
        checkingAborted.mode == .awake && !checkingAborted.fused,
        "an interrupted self-check returns to awake without fusing"
    )
    expect(
        sleepDecision(&checkingAborted, at: 10_000),
        "the session can still sleep after an interrupted self-check"
    )
    var awakeAbort = MonitorSleepState(enabled: true)
    awakeAbort.abortSelfCheck()
    expect(
        awakeAbort.mode == .awake && !awakeAbort.fused,
        "aborting outside a self-check changes nothing"
    )

    // --- PrerollGate: hold, tap release, 300 ms and 28 800 B limits ---
    // A zero base keeps `now - startedAt` bit-exact against the literal caps.
    let gateBase: TimeInterval = 0
    var gate = PrerollGate()
    expect(
        gate.admit(bytes: 1920, tapDelivered: false, now: gateBase) == .pass,
        "an unarmed pre-roll gate passes audio"
    )
    gate.arm(now: gateBase)
    expect(
        gate.admit(bytes: 1920, tapDelivered: false, now: gateBase + 0.01) == .hold,
        "an armed gate holds the first chunks"
    )
    expect(
        gate.admit(bytes: 1920, tapDelivered: false, now: gateBase + 0.299) == .hold,
        "the gate holds until its time limit"
    )
    expect(
        gate.admit(bytes: 1920, tapDelivered: false, now: gateBase + 0.3)
            == .release(.timeout),
        "the gate releases at the 300 ms limit"
    )
    gate.arm(now: gateBase)
    expect(
        gate.admit(bytes: 1920, tapDelivered: true, now: gateBase + 0.01)
            == .release(.tapDelivered),
        "the gate releases as soon as the tap delivered"
    )
    gate.arm(now: gateBase)
    expect(
        gate.admit(bytes: 20_000, tapDelivered: false, now: gateBase) == .hold,
        "a large first chunk is still held"
    )
    expect(
        gate.admit(bytes: 9_000, tapDelivered: false, now: gateBase) == .release(.cap),
        "the gate releases at the byte limit"
    )
    gate.disarm()
    expect(
        gate.admit(bytes: 4096, tapDelivered: false, now: gateBase + 10) == .pass,
        "a disarmed gate passes audio"
    )

    // --- Pre-roll release window: only the newest 200 ms reach the player ---
    expect(
        PrerollGate.releaseWindowBytes / PrerollGate.pcmBytesPerMillisecond == 200,
        "the pre-roll release window is 200 ms of PCM16"
    )
    let smallRelease = PrerollGate.releasePlan(bufferedBytes: [3], currentBytes: 8)
    expect(
        smallRelease.keepCount == 1 && smallRelease.droppedBytes == 0,
        "a release under the window keeps every buffered chunk"
    )
    let exactRelease = PrerollGate.releasePlan(
        bufferedBytes: [PrerollGate.releaseWindowBytes - 1920],
        currentBytes: 1920
    )
    expect(
        exactRelease.keepCount == 1 && exactRelease.droppedBytes == 0,
        "a release exactly at the window keeps every chunk"
    )
    let timeoutRelease = PrerollGate.releasePlan(
        bufferedBytes: Array(repeating: 1920, count: 15),
        currentBytes: 0
    )
    expect(
        timeoutRelease.keepCount == 10 && timeoutRelease.droppedBytes == 9_600,
        "a 300 ms release keeps the newest 200 ms and drops the oldest 100 ms"
    )
    expect(
        timeoutRelease.droppedBytes / PrerollGate.pcmBytesPerMillisecond == 100,
        "the dropped summary is reported in whole milliseconds"
    )
    let cappedRelease = PrerollGate.releasePlan(
        bufferedBytes: Array(repeating: 1920, count: 15),
        currentBytes: 1920
    )
    expect(
        cappedRelease.keepCount == 9 && cappedRelease.droppedBytes == 11_520,
        "a release tripped by a chunk keeps at most the window including that chunk"
    )
    let coalescedRelease = PrerollGate.releasePlan(
        bufferedBytes: [16_384],
        currentBytes: 16_384
    )
    expect(
        coalescedRelease.keepCount == 0 && coalescedRelease.droppedBytes == 16_384,
        "two coalesced reads keep only the live one, never more than the window"
    )
    let oversizedLive = PrerollGate.releasePlan(
        bufferedBytes: [1920],
        currentBytes: PrerollGate.releaseWindowBytes + 2
    )
    expect(
        oversizedLive.keepCount == 0 && oversizedLive.droppedBytes == 1920,
        "a live chunk larger than the window is still released, never split"
    )
    expect(
        PrerollGate.releasePlan(bufferedBytes: [], currentBytes: 0).droppedBytes == 0,
        "an empty release drops nothing"
    )

    // --- Configuration-change and idle self-check gates ---
    expect(
        shouldAcceptMonitorConfigChange(
            now: uptime0 + 2,
            lastArmedAt: uptime0,
            engineHealthy: true,
            mode: .awake,
            pending: false
        ),
        "a configuration change is accepted while awake and cooled down"
    )
    expect(
        !shouldAcceptMonitorConfigChange(
            now: uptime0 + 0.5,
            lastArmedAt: uptime0,
            engineHealthy: true,
            mode: .awake,
            pending: false
        ),
        "a configuration change inside the cooldown is dropped"
    )
    expect(
        !shouldAcceptMonitorConfigChange(
            now: uptime0 + 2,
            lastArmedAt: uptime0,
            engineHealthy: true,
            mode: .awake,
            pending: true
        ),
        "a configuration change while one is pending is dropped"
    )
    expect(
        !shouldAcceptMonitorConfigChange(
            now: uptime0 + 2,
            lastArmedAt: uptime0,
            engineHealthy: true,
            mode: .sleeping,
            pending: false
        ),
        "a configuration change while asleep is dropped"
    )
    expect(
        !shouldAcceptMonitorConfigChange(
            now: uptime0 + 2,
            lastArmedAt: uptime0,
            engineHealthy: false,
            mode: .awake,
            pending: false
        ),
        "a configuration change with a sick engine is dropped"
    )
    expect(
        shouldRunIdleSelfCheck(
            now: uptime0 + 6,
            lastCheckAt: uptime0,
            mode: .sleeping,
            pending: false,
            healthy: true
        ),
        "an idle hardware event starts one self-check"
    )
    expect(
        !shouldRunIdleSelfCheck(
            now: uptime0 + 4,
            lastCheckAt: uptime0,
            mode: .sleeping,
            pending: false,
            healthy: true
        ),
        "idle self-checks are rate limited"
    )
    expect(
        !shouldRunIdleSelfCheck(
            now: uptime0 + 6,
            lastCheckAt: uptime0,
            mode: .awake,
            pending: false,
            healthy: true
        ),
        "no idle self-check while awake"
    )
    expect(
        !shouldRunIdleSelfCheck(
            now: uptime0 + 6,
            lastCheckAt: uptime0,
            mode: .sleeping,
            pending: true,
            healthy: true
        ),
        "no second idle self-check while one runs"
    )
    expect(
        !shouldRunIdleSelfCheck(
            now: uptime0 + 6,
            lastCheckAt: uptime0,
            mode: .sleeping,
            pending: false,
            healthy: false
        ),
        "no idle self-check while the engine is unhealthy"
    )

    // --- Queue log gate and profile watch helpers ---
    expect(
        shouldLogQueueLine(idleSeconds: 10, queueMs: 0),
        "queue lines print while audio flows"
    )
    expect(
        shouldLogQueueLine(idleSeconds: 9.9, queueMs: 0),
        "queue=0ms lines print inside the silence window"
    )
    expect(
        !shouldLogQueueLine(idleSeconds: 11, queueMs: 0),
        "queue=0ms lines are silenced while idle"
    )
    expect(
        shouldLogQueueLine(idleSeconds: 11, queueMs: 40),
        "a non-zero backlog still prints while idle"
    )
    expect(
        profileChangeCandidate(lastApplied: .shirt, fileProfile: .shirt) == nil,
        "an unchanged profile triggers no live switch"
    )
    expect(
        profileChangeCandidate(lastApplied: .shirt, fileProfile: .off) == .off,
        "a changed profile is reported once"
    )

    // --- Buffer pool sizing and reuse ---
    expect(
        bufferPoolCapacityFrames(0) == 1024,
        "pool capacity has a 1024-frame floor"
    )
    expect(
        bufferPoolCapacityFrames(960) == 1024,
        "pool capacity covers a 20 ms chunk"
    )
    expect(
        bufferPoolCapacityFrames(1025) == 2048,
        "pool capacity rounds up to a power of two"
    )
    expect(
        bufferPoolCapacityFrames(8192) == 8192,
        "pool capacity keeps an exact power of two"
    )
    var numberPool = ReusablePool<NSNumber>(limit: 2)
    expect(
        numberPool.take(where: { _ in true }) == nil,
        "an empty pool returns nothing"
    )
    let firstNumber = NSNumber(value: 1)
    let secondNumber = NSNumber(value: 2)
    let thirdNumber = NSNumber(value: 3)
    numberPool.give(firstNumber)
    numberPool.give(secondNumber)
    numberPool.give(thirdNumber)
    expect(
        numberPool.take(where: { $0.intValue == 2 }) === secondNumber,
        "the pool returns a matching element"
    )
    expect(
        numberPool.take(where: { _ in true }) === firstNumber,
        "the pool keeps arrival order"
    )
    expect(
        numberPool.take(where: { _ in true }) == nil,
        "the pool never exceeds its limit"
    )
    numberPool.give(thirdNumber)
    expect(
        numberPool.take(where: { _ in true }) === thirdNumber,
        "an element can be pooled again"
    )

    // --- CLI: the flag is opt-in and does not disturb the other options ---
    let defaultOptions = parseArguments(["pcm2blackhole"])
    expect(
        !defaultOptions.monitorIdleSleep,
        "idle sleep is off unless the flag is passed"
    )
    let flagOptions = parseArguments(["pcm2blackhole", "--monitor-idle-sleep"])
    expect(
        flagOptions.monitorIdleSleep,
        "the idle-sleep flag turns the feature on"
    )
    let combinedOptions = parseArguments(
        ["pcm2blackhole", "--self-test", "--monitor-idle-sleep"]
    )
    expect(
        combinedOptions.monitorIdleSleep && combinedOptions.selfTest,
        "the idle-sleep flag coexists with --self-test"
    )

    // --- BridgeDsp: byte-for-byte equal to a directly driven processor ---
    func payload(_ count: Int, seed: UInt8) -> Data {
        var out = Data(count: count)
        for i in 0..<count {
            out[i] = UInt8(truncatingIfNeeded: Int(seed) + i * 7)
        }
        return out
    }
    func facadeCase(
        _ label: String,
        profile: AudioProfile,
        steps: [(AudioProfile?, Data)]
    ) {
        let facade = BridgeDsp(profile: profile)
        let direct = AudioProcessor(profile: profile)
        var facadeOut = Data()
        var directOut = Data()
        for (next, chunk) in steps {
            if let next {
                facade.setProfile(next)
                direct.setProfile(next)
            }
            facadeOut.append(facade.process(chunk))
            directOut.append(direct.process(chunk))
        }
        expect(
            facadeOut == directOut,
            "facade \(label) equals the direct processor"
        )
    }
    facadeCase(
        "off 3B then 8B",
        profile: .off,
        steps: [(nil, payload(3, seed: 1)), (nil, payload(8, seed: 4))]
    )
    facadeCase(
        "off even chunks",
        profile: .off,
        steps: [
            (nil, payload(2, seed: 9)),
            (nil, payload(4, seed: 9)),
            (nil, payload(1920, seed: 9)),
            (nil, payload(8192, seed: 9)),
        ]
    )
    facadeCase(
        "off empty then 8B",
        profile: .off,
        steps: [(nil, Data()), (nil, payload(8, seed: 2))]
    )
    facadeCase(
        "off to shirt",
        profile: .off,
        steps: [
            (nil, payload(1920, seed: 3)),
            (.shirt, payload(1921, seed: 4)),
            (nil, payload(1920, seed: 5)),
        ]
    )
    facadeCase(
        "shirt to off",
        profile: .shirt,
        steps: [
            (nil, payload(1920, seed: 6)),
            (.off, payload(1921, seed: 7)),
            (nil, payload(1920, seed: 8)),
        ]
    )
    facadeCase(
        "profile switch while carrying an odd byte",
        profile: .shirt,
        steps: [
            (nil, payload(3, seed: 1)),
            (.off, payload(1920, seed: 2)),
            (nil, payload(7, seed: 3)),
        ]
    )
    facadeCase(
        "shirt off shirt",
        profile: .shirt,
        steps: [
            (.off, payload(1921, seed: 1)),
            (.shirt, payload(1920, seed: 2)),
            (nil, payload(1920, seed: 3)),
        ]
    )
    let usedFacade = BridgeDsp(profile: .shirt)
    _ = usedFacade.process(payload(1920, seed: 11))
    usedFacade.reset()
    let freshFacade = BridgeDsp(profile: .shirt)
    let facadeProbe = payload(1920, seed: 12)
    expect(
        usedFacade.process(facadeProbe) == freshFacade.process(facadeProbe),
        "a reset facade equals a fresh facade"
    )
    let passthroughFacade = BridgeDsp(profile: .off)
    let fastInput = payload(1920, seed: 13)
    let fastOutput = passthroughFacade.process(fastInput)
    let sameStorage = fastInput.withUnsafeBytes { inputRaw in
        fastOutput.withUnsafeBytes { outputRaw in
            inputRaw.baseAddress == outputRaw.baseAddress
        }
    }
    expect(
        sameStorage,
        "the off fast path returns the input storage"
    )

    // --- LogBackpressure: the asynchronous log queue stays bounded ---
    var logPressure = LogBackpressure()
    var admittedLines = 0
    for _ in 0..<LogBackpressure.maxPending {
        if logPressure.admit() { admittedLines += 1 }
    }
    expect(
        admittedLines == LogBackpressure.maxPending,
        "log queue admits up to its bound"
    )
    expect(!logPressure.admit(), "log queue rejects beyond its bound")
    expect(logPressure.dropped == 1, "log queue counts dropped lines")
    logPressure.finish()
    expect(logPressure.admit(), "log queue admits once a write finishes")
    expect(logPressure.takeDropped() == 1, "dropped lines are reported once")
    expect(
        logPressure.takeDropped() == 0,
        "dropped line counter resets after reporting"
    )

    // --- noHearShouldResetRestarts / noHearEffectiveHeardAt: restart grace
    // must not reset noHearRestarts and starve rebindMonitor() ---
    do {
        let checkNow = t0.addingTimeInterval(10.0)
        let oldRealHeard = t0
        let freshRestartGrace = checkNow.addingTimeInterval(-0.2)
        expect(
            !noHearShouldResetRestarts(now: checkNow, lastRealHeardAt: oldRealHeard),
            "post-restart grace alone does not reset noHearRestarts"
        )
        expect(
            noHearShouldResetRestarts(
                now: checkNow,
                lastRealHeardAt: checkNow.addingTimeInterval(-0.2)
            ),
            "genuine recent tap readback resets noHearRestarts"
        )
        let effective = noHearEffectiveHeardAt(
            lastRealHeardAt: oldRealHeard,
            lastRestartGraceAt: freshRestartGrace
        )
        expect(
            !noHearShouldFire(
                now: checkNow,
                lastHeardAt: effective,
                lastLoudOutAt: checkNow.addingTimeInterval(-0.02),
                loudRunStartAt: t0.addingTimeInterval(1.0)
            ),
            "post-restart grace still protects noHearShouldFire immediately after restart"
        )
        expect(
            noHearShouldFire(
                now: freshRestartGrace.addingTimeInterval(2.0),
                lastHeardAt: effective,
                lastLoudOutAt: freshRestartGrace.addingTimeInterval(1.98),
                loudRunStartAt: freshRestartGrace.addingTimeInterval(0.1)
            ),
            "noHearShouldFire trips once post-restart grace expires without real readback"
        )
    }

    // --- NoHearPulseTracker: intermittent short utterances vs. readback ---
    do {
        func pulseDate(_ ms: Int) -> Date {
            t0.addingTimeInterval(Double(ms) / 1000.0)
        }

        struct PulseSimResult {
            var continuousHits: Int
            var trackerFires: Int
            var firstFireMs: Int?
        }

        // 20 ms PCM cadence over one minute. Loud chunks follow the schedule()
        // rule; watchdog ticks run at the requested rate and phase. A loud chunk
        // at a tick's instant is applied before the tick. With a readback delay
        // the latest heard chunk feeds the predicates; a recent readback resets
        // the tracker and skips both predicates like the allowed branch does.
        func simulatePulses(
            loudMs: Int,
            quietMs: Int,
            rate: Double,
            phaseMs: Int,
            readbackDelayMs: Int?
        ) -> PulseSimResult {
            let durationMs = 60000
            let cadenceMs = 20
            let steps = durationMs / cadenceMs
            let periodMs = max(1, loudMs + quietMs)
            let periodSteps = periodMs / cadenceMs
            let loudSteps = loudMs / cadenceMs
            let tickPeriodMs = Int((1000.0 / rate).rounded())
            var ticks: [Int] = []
            var tick = 0
            while phaseMs + tick * tickPeriodMs < durationMs {
                ticks.append(phaseMs + tick * tickPeriodMs)
                tick += 1
            }
            var tickIndex = 0
            var lastLoudOutAt = Date.distantPast
            var loudRunStartAt = Date.distantPast
            var lastRealHeardAt = Date.distantPast
            var pendingHeardMs: [Int] = []
            var heardIndex = 0
            var pulseTracker = NoHearPulseTracker()
            var continuousHits = 0
            var fireTimesMs: [Int] = []
            for i in 0..<steps {
                let nowMs = i * cadenceMs
                let now = pulseDate(nowMs)
                if loudSteps > 0 && (i % periodSteps) < loudSteps {
                    if lastLoudOutAt == Date.distantPast
                        || now.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
                        loudRunStartAt = now
                    }
                    lastLoudOutAt = now
                    if let delay = readbackDelayMs {
                        pendingHeardMs.append(nowMs + delay)
                    }
                }
                while tickIndex < ticks.count && ticks[tickIndex] <= nowMs {
                    let tickMs = ticks[tickIndex]
                    tickIndex += 1
                    if readbackDelayMs != nil {
                        while heardIndex < pendingHeardMs.count
                            && pendingHeardMs[heardIndex] <= tickMs {
                            let heardAt = pulseDate(pendingHeardMs[heardIndex])
                            if lastRealHeardAt == Date.distantPast || heardAt > lastRealHeardAt {
                                lastRealHeardAt = heardAt
                            }
                            heardIndex += 1
                        }
                    }
                    let tickNow = pulseDate(tickMs)
                    if tickNow.timeIntervalSince(lastRealHeardAt) < 0.5 {
                        pulseTracker.reset()
                        continue
                    }
                    if noHearShouldFire(
                        now: tickNow,
                        lastHeardAt: lastRealHeardAt,
                        lastLoudOutAt: lastLoudOutAt,
                        loudRunStartAt: loudRunStartAt
                    ) {
                        continuousHits += 1
                    }
                    if pulseTracker.observe(
                        now: tickNow,
                        loudRunStartAt: loudRunStartAt,
                        lastLoudOutAt: lastLoudOutAt,
                        lastRealHeardAt: lastRealHeardAt
                    ) {
                        fireTimesMs.append(tickMs)
                    }
                }
            }
            return PulseSimResult(
                continuousHits: continuousHits,
                trackerFires: fireTimesMs.count,
                firstFireMs: fireTimesMs.first
            )
        }

        // 20 ms PCM cadence with healthy readback for the first healthyMs and
        // none afterwards for deadMs. The loud schedule, tick cadence, recent
        // readback reset and predicates follow the production watchdog rules;
        // a chunk scheduled at or after healthyMs is never heard back.
        func simulatePulsesStoppingReadback(
            loudMs: Int,
            quietMs: Int,
            healthyMs: Int,
            deadMs: Int,
            readbackDelayMs: Int,
            rate: Double,
            phaseMs: Int
        ) -> PulseSimResult {
            let durationMs = healthyMs + deadMs
            let cadenceMs = 20
            let steps = durationMs / cadenceMs
            let periodMs = max(1, loudMs + quietMs)
            let periodSteps = periodMs / cadenceMs
            let loudSteps = loudMs / cadenceMs
            let tickPeriodMs = Int((1000.0 / rate).rounded())
            var ticks: [Int] = []
            var tick = 0
            while phaseMs + tick * tickPeriodMs < durationMs {
                ticks.append(phaseMs + tick * tickPeriodMs)
                tick += 1
            }
            var tickIndex = 0
            var lastLoudOutAt = Date.distantPast
            var loudRunStartAt = Date.distantPast
            var lastRealHeardAt = Date.distantPast
            var pendingHeardMs: [Int] = []
            var heardIndex = 0
            var pulseTracker = NoHearPulseTracker()
            var continuousHits = 0
            var fireTimesMs: [Int] = []
            for i in 0..<steps {
                let nowMs = i * cadenceMs
                let now = pulseDate(nowMs)
                if loudSteps > 0 && (i % periodSteps) < loudSteps {
                    if lastLoudOutAt == Date.distantPast
                        || now.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
                        loudRunStartAt = now
                    }
                    lastLoudOutAt = now
                    if nowMs < healthyMs {
                        pendingHeardMs.append(nowMs + readbackDelayMs)
                    }
                }
                while tickIndex < ticks.count && ticks[tickIndex] <= nowMs {
                    let tickMs = ticks[tickIndex]
                    tickIndex += 1
                    while heardIndex < pendingHeardMs.count
                        && pendingHeardMs[heardIndex] <= tickMs {
                        let heardAt = pulseDate(pendingHeardMs[heardIndex])
                        if lastRealHeardAt == Date.distantPast || heardAt > lastRealHeardAt {
                            lastRealHeardAt = heardAt
                        }
                        heardIndex += 1
                    }
                    let tickNow = pulseDate(tickMs)
                    if tickNow.timeIntervalSince(lastRealHeardAt) < 0.5 {
                        pulseTracker.reset()
                        continue
                    }
                    if noHearShouldFire(
                        now: tickNow,
                        lastHeardAt: lastRealHeardAt,
                        lastLoudOutAt: lastLoudOutAt,
                        loudRunStartAt: loudRunStartAt
                    ) {
                        continuousHits += 1
                    }
                    if pulseTracker.observe(
                        now: tickNow,
                        loudRunStartAt: loudRunStartAt,
                        lastLoudOutAt: lastLoudOutAt,
                        lastRealHeardAt: lastRealHeardAt
                    ) {
                        fireTimesMs.append(tickMs)
                    }
                }
            }
            return PulseSimResult(
                continuousHits: continuousHits,
                trackerFires: fireTimesMs.count,
                firstFireMs: fireTimesMs.first
            )
        }

        struct PulseTickState {
            var tickMs: Int
            var fired: Bool
            var missedCount: Int
            var pendingRunStart: Date?
            var lastFinalizedRunStart: Date?
            var missedPulseStarts: [Date]
        }

        func runPulseTicks(
            pulses: [Int],
            loudMs: Int = 400,
            ticks: [Int],
            heardAt: (Int) -> Date,
            startingTracker: NoHearPulseTracker = NoHearPulseTracker()
        ) -> (states: [PulseTickState], tracker: NoHearPulseTracker) {
            var lastLoudOutAt = Date.distantPast
            var loudRunStartAt = Date.distantPast
            var pulseTracker = startingTracker
            var states: [PulseTickState] = []
            var chunks: [Int] = []
            for start in pulses {
                var chunk = start
                while chunk < start + loudMs {
                    chunks.append(chunk)
                    chunk += 20
                }
            }
            chunks.sort()
            var chunkIndex = 0
            for tickMs in ticks {
                while chunkIndex < chunks.count && chunks[chunkIndex] <= tickMs {
                    let now = pulseDate(chunks[chunkIndex])
                    chunkIndex += 1
                    if lastLoudOutAt == Date.distantPast
                        || now.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
                        loudRunStartAt = now
                    }
                    lastLoudOutAt = now
                }
                let tickNow = pulseDate(tickMs)
                let fired = pulseTracker.observe(
                    now: tickNow,
                    loudRunStartAt: loudRunStartAt,
                    lastLoudOutAt: lastLoudOutAt,
                    lastRealHeardAt: heardAt(tickMs)
                )
                states.append(PulseTickState(
                    tickMs: tickMs,
                    fired: fired,
                    missedCount: pulseTracker.missedCount,
                    pendingRunStart: pulseTracker.pendingRunStart,
                    lastFinalizedRunStart: pulseTracker.lastFinalizedRunStart,
                    missedPulseStarts: pulseTracker.missedPulseStarts
                ))
            }
            return (states, pulseTracker)
        }

        expect(
            closeEnough(noHearLoudWindowSeconds, 0.7)
                && closeEnough(noHearGraceSeconds, 1.5)
                && closeEnough(noHearRecentReadbackSeconds, 0.5)
                && closeEnough(noHearPulseWindowSeconds, 30.0)
                && noHearPulseThreshold == 6,
            "missed-pulse constants keep their pinned values"
        )
        expect(
            NoHearPulseTracker() == NoHearPulseTracker()
                && NoHearPulseTracker().missedCount == 0
                && NoHearPulseTracker().pendingRunStart == nil
                && NoHearPulseTracker().lastFinalizedRunStart == nil,
            "a new pulse tracker starts empty"
        )

        let intermittent = simulatePulses(
            loudMs: 400, quietMs: 1600, rate: 1.0, phaseMs: 0, readbackDelayMs: nil
        )
        expect(
            intermittent.trackerFires == 4 && intermittent.firstFireMs == 12000
                && intermittent.continuousHits == 0,
            "400 ms utterances for one minute fire the missed-pulse tracker four times"
        )
        let healthyPhase0 = simulatePulses(
            loudMs: 400, quietMs: 1600, rate: 1.0, phaseMs: 0, readbackDelayMs: 320
        )
        expect(
            healthyPhase0.trackerFires == 0 && healthyPhase0.continuousHits == 0,
            "healthy 320 ms readback never fires the missed-pulse tracker (phase 0)"
        )
        let healthyPhaseHalf = simulatePulses(
            loudMs: 400, quietMs: 1600, rate: 1.0, phaseMs: 500, readbackDelayMs: 320
        )
        expect(
            healthyPhaseHalf.trackerFires == 0 && healthyPhaseHalf.continuousHits == 0,
            "healthy 320 ms readback never fires the missed-pulse tracker (phase 0.5)"
        )
        let silence = simulatePulses(
            loudMs: 0, quietMs: 2000, rate: 1.0, phaseMs: 0, readbackDelayMs: nil
        )
        expect(
            silence.trackerFires == 0 && silence.continuousHits == 0,
            "pure silence never fires the continuous predicate or the tracker"
        )
        let continuous = simulatePulses(
            loudMs: 1600, quietMs: 400, rate: 1.0, phaseMs: 0, readbackDelayMs: nil
        )
        expect(
            continuous.continuousHits == 58 && continuous.trackerFires == 0,
            "continuous speech keeps 58 continuous hits without tracker fires"
        )

        let heardPulse = runPulseTicks(
            pulses: [0, 2000, 4000, 6000, 8000, 12000],
            ticks: Array(stride(from: 1000, through: 20000, by: 1000)),
            heardAt: { tickMs in tickMs >= 13000 ? pulseDate(12500) : Date.distantPast }
        ).states
        let heardAt11 = heardPulse.first { $0.tickMs == 11000 }
        let heardAt12 = heardPulse.first { $0.tickMs == 12000 }
        let heardAt13 = heardPulse.first { $0.tickMs == 13000 }
        expect(
            heardAt11?.missedCount == 5 && heardAt12?.missedCount == 5
                && heardAt12?.fired == false && heardAt13?.fired == false
                && heardAt13?.missedCount == 0 && heardAt13?.pendingRunStart == pulseDate(12000)
                && heardPulse.allSatisfy { !$0.fired }
                && heardPulse.filter { $0.tickMs >= 13000 }.allSatisfy { $0.missedCount == 0 },
            "a heard pulse clears five accumulated misses on the observe that sees it"
        )

        let windowed = runPulseTicks(
            pulses: [0, 2000, 4000, 6000, 8000, 39400],
            ticks: Array(stride(from: 1000, through: 60000, by: 1000)),
            heardAt: { _ in Date.distantPast }
        ).states
        expect(
            windowed.allSatisfy { !$0.fired }
                && windowed.first { $0.tickMs == 10000 }?.missedCount == 5
                && (windowed.map { $0.missedCount }.max() ?? 0) == 5
                && windowed.last?.missedCount == 1,
            "five missed pulses, 31 s of quiet and one more do not fire"
        )

        let singleRun = runPulseTicks(
            pulses: [0],
            ticks: Array(stride(from: 0, through: 11000, by: 1000)),
            heardAt: { _ in Date.distantPast }
        ).states
        expect(
            singleRun.allSatisfy { !$0.fired }
                && singleRun.map { $0.missedCount } == [0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]
                && singleRun.first { $0.tickMs == 2000 }?.lastFinalizedRunStart == pulseDate(0)
                && singleRun.last?.missedPulseStarts == [pulseDate(0)],
            "a single loud run is finalized once and never recaptured over ten ticks"
        )

        let beforeReset = runPulseTicks(
            pulses: [0, 2000, 4000, 6000, 8000, 10000],
            ticks: Array(stride(from: 1000, through: 10000, by: 1000)),
            heardAt: { _ in Date.distantPast }
        )
        var resetTracker = beforeReset.tracker
        let hadState = resetTracker.missedCount == 5
            && resetTracker.pendingRunStart == pulseDate(10000)
            && resetTracker.lastFinalizedRunStart == pulseDate(8000)
        resetTracker.reset()
        expect(
            hadState && resetTracker == NoHearPulseTracker()
                && resetTracker.missedCount == 0
                && resetTracker.missedPulseStarts.isEmpty
                && resetTracker.pendingRunStart == nil
                && resetTracker.lastFinalizedRunStart == nil,
            "reset restores the pulse tracker to its initial state"
        )
        let afterReset = runPulseTicks(
            pulses: [20000],
            ticks: [21000, 22000, 23000, 24000],
            heardAt: { _ in Date.distantPast },
            startingTracker: resetTracker
        ).states
        expect(
            afterReset.allSatisfy { !$0.fired }
                && afterReset.last?.missedCount == 1
                && afterReset.last?.lastFinalizedRunStart == pulseDate(20000),
            "one missed pulse after reset does not fire"
        )

        // A pulse that was heard back must not pin the tracker: a heard run
        // followed by eight unheard 400 ms runs with the readback time frozen
        // still accumulates and fires exactly once.
        let heardThenMissed = runPulseTicks(
            pulses: [2000, 4000, 6000, 8000, 10000, 12000, 14000, 16000, 18000],
            ticks: Array(stride(from: 1000, through: 20000, by: 1000)),
            heardAt: { tickMs in tickMs >= 3000 ? pulseDate(2400) : Date.distantPast }
        ).states
        let heardAt3000 = heardThenMissed.first { $0.tickMs == 3000 }
        expect(
            heardThenMissed.filter { $0.fired }.map { $0.tickMs } == [16000]
                && heardAt3000?.fired == false
                && heardAt3000?.missedCount == 0
                && heardAt3000?.pendingRunStart == pulseDate(2000),
            "a heard pulse followed by eight unheard 400 ms runs fires exactly once"
        )

        // Healthy readback for 12 s followed by a dead device: 400 ms
        // utterances at 1 Hz phase 0.5 must still fire inside the bounded
        // window after the readback stops.
        let healthyThenDead = simulatePulsesStoppingReadback(
            loudMs: 400, quietMs: 1600, healthyMs: 12000, deadMs: 60000,
            readbackDelayMs: 320, rate: 1.0, phaseMs: 500
        )
        expect(
            healthyThenDead.firstFireMs.map { $0 > 12000 && $0 <= 12000 + 13000 } == true
                && healthyThenDead.continuousHits == 0,
            "healthy readback for 12 s then dead 400 ms pulses fire within 13 s of the stop"
        )
    }

    // --- Parent watchdog: getppid() works under App Sandbox EPERM ---
    expect(
        evaluateParentWatchdog(
            parentPid: 4200,
            initialPpid: 4200,
            currentPpid: 1,
            killResult: -1,
            killErrno: EPERM
        ) == .exit,
        "parent watchdog exits when getppid changes even if kill returns EPERM"
    )
    expect(
        evaluateParentWatchdog(
            parentPid: 4200,
            initialPpid: 4200,
            currentPpid: 4200,
            killResult: -1,
            killErrno: EPERM
        ) == .alive,
        "parent watchdog treats direct parent as alive when getppid matches under EPERM"
    )
    expect(
        evaluateParentWatchdog(
            parentPid: 4200,
            initialPpid: 9999,
            currentPpid: 9999,
            killResult: -1,
            killErrno: EPERM
        ) == .warnEperm,
        "parent watchdog warns on EPERM when monitoring a non-direct parent"
    )
    expect(
        evaluateParentWatchdog(
            parentPid: 4200,
            initialPpid: 9999,
            currentPpid: 9999,
            killResult: -1,
            killErrno: ESRCH
        ) == .exit,
        "parent watchdog exits on ESRCH for non-direct parent"
    )
    expect(
        evaluateParentWatchdog(
            parentPid: 4200,
            initialPpid: 9999,
            currentPpid: 9999,
            killResult: 0,
            killErrno: 0
        ) == .alive,
        "parent watchdog stays alive when kill succeeds"
    )

    // --- AudioProcessor: leaving .close after silent .far must not drop/pop ---
    do {
        func pcmRms(_ data: Data) -> Double {
            let count = data.count / 2
            guard count > 0 else { return 0 }
            var sumSq = 0.0
            data.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let s = Double(samples[i]) / 32768.0
                    sumSq += s * s
                }
            }
            return sqrt(sumSq / Double(count))
        }
        func makeSineData(samples: Int, hz: Double = 440.0, amp: Double = 0.25) -> Data {
            var pcm = [Int16](repeating: 0, count: samples)
            for i in 0..<samples {
                let v = amp * 32767.0 * sin(2.0 * Double.pi * hz * Double(i) / 48000.0)
                pcm[i] = Int16(max(-32768.0, min(32767.0, v.rounded())))
            }
            return pcm.withUnsafeBufferPointer { Data(buffer: $0) }
        }

        let proc = AudioProcessor(profile: .far)
        // Drive expander deeply closed (~-40 dB) with 0.5 s silence in .far.
        let silence = Data(count: 24000 * 2)
        _ = proc.process(silence)

        // Switch to .close and feed 0.25 s loud tone so gateGainDb ramps back to 0 dB.
        proc.setProfile(.close)
        let closeOut = proc.process(makeSineData(samples: 12000))
        let closeTail = closeOut.suffix(480 * 2)
        let closeTailRms = pcmRms(closeTail)
        expect(
            closeTailRms > 0.05,
            "close profile reaches steady loud output after silent far"
        )

        // Switch to .shirt on continuous loud tone: the first 10 ms must NOT
        // suffer a -25..-40 dB cliff from stale gateGainDb.
        proc.setProfile(.shirt)
        let shirtOut = proc.process(makeSineData(samples: 4800))
        let shirtHead = shirtOut.prefix(480 * 2)
        let shirtHeadRms = pcmRms(shirtHead)
        let ratio = closeTailRms > 0 ? shirtHeadRms / closeTailRms : 0
        expect(
            ratio > 0.5,
            "far(silent) -> close(loud) -> shirt(loud) has no stale gateGainDb cliff (ratio=\(String(format: "%.3f", ratio)))"
        )
    }

    // --- connectTCP: socket is O_NONBLOCK so drained read never deadlocks ---
    do {
        let serverFd = socket(AF_INET, SOCK_STREAM, 0)
        expect(serverFd >= 0, "tcp nonblock test creates loopback listener")
        if serverFd >= 0 {
            defer { close(serverFd) }
            var reuse: Int32 = 1
            _ = setsockopt(
                serverFd,
                SOL_SOCKET,
                SO_REUSEADDR,
                &reuse,
                socklen_t(MemoryLayout<Int32>.size)
            )
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(serverFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            expect(bound == 0 && listen(serverFd, 1) == 0, "tcp nonblock listener binds port 0")

            var boundAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let gotName = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(serverFd, $0, &addrLen)
                }
            }
            let boundPort = UInt16(bigEndian: boundAddr.sin_port)
            expect(gotName == 0 && boundPort > 0, "tcp nonblock listener got ephemeral port")

            if gotName == 0 && boundPort > 0,
               let clientFd = connectTCP(host: "127.0.0.1", port: boundPort) {
                defer { close(clientFd) }
                let flags = fcntl(clientFd, F_GETFL)
                expect(
                    flags >= 0 && (flags & O_NONBLOCK) != 0,
                    "connectTCP sets O_NONBLOCK on connected socket"
                )
                let peerFd = accept(serverFd, nil, nil)
                expect(peerFd >= 0, "tcp nonblock listener accepts client")
                if peerFd >= 0 {
                    var payload: [UInt8] = [1, 2, 3, 4]
                    _ = Darwin.write(peerFd, &payload, payload.count)
                    var readBuf = [UInt8](repeating: 0, count: 16)
                    // Wait briefly for loopback delivery then drain completely.
                    var pfd = pollfd(fd: clientFd, events: Int16(POLLIN), revents: 0)
                    _ = poll(&pfd, 1, 500)
                    let firstRead = Darwin.read(clientFd, &readBuf, readBuf.count)
                    expect(firstRead == 4, "tcp nonblock test drains available bytes")
                    errno = 0
                    let secondRead = Darwin.read(clientFd, &readBuf, readBuf.count)
                    let secondErr = errno
                    expect(
                        secondRead == -1 && (secondErr == EAGAIN || secondErr == EWOULDBLOCK),
                        "subsequent read on drained TCP socket returns EAGAIN instead of blocking"
                    )
                    close(peerFd)
                    var eofPoll = pollfd(fd: clientFd, events: Int16(POLLIN), revents: 0)
                    _ = poll(&eofPoll, 1, 500)
                    let eofRead = Darwin.read(clientFd, &readBuf, readBuf.count)
                    expect(eofRead == 0, "non-blocking TCP socket reports EOF cleanly on peer close")
                }
            } else {
                expect(false, "connectTCP connects to loopback ephemeral port")
            }
        }
    }

    // Real queue path: one line through writeLog/flushLogs must leave nothing
    // pending (and must not trap when stderr is a closed pipe).
    writeLog("[Bridge] self-test log queue probe")
    flushLogs()
    logLock.lock()
    let pendingAfterFlush = logBackpressure.pending
    logLock.unlock()
    expect(pendingAfterFlush == 0, "log queue drains on flush")

    if selfTestFailures == 0 {
        print("SELF-TEST PASS")
        return true
    }
    print("SELF-TEST FAIL (\(selfTestFailures) failures)")
    return false
}
