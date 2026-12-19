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

    // Verify passes when the queue recovered.
    queue = QueueDecision()
    _ = queue.evaluate(now: t0, queueMs: 400, dropStillOutstanding: false)
    _ = queue.evaluate(now: t0 + 1, queueMs: 400, dropStillOutstanding: false)
    verdict = queue.evaluate(now: t0 + 3, queueMs: 150, dropStillOutstanding: false)
    expect(verdict.action == .none && verdict.verified, "queue verify passes after recovery")
    expect(queue.dropsSinceRestart == 0, "successful verify clears drop escalation")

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
