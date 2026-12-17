// Adversarial harness for the bridge's idle-sleep decision code, the pre-roll
// gate, the configuration-change / queue-log policies, the PCM buffer pool, the
// DSP facade and the profile-file reload reader.
//
// How it is built: bridge/main.swift is a program entry point and cannot be
// linked into a second executable, so the runner extracts the pure decision
// declarations from it into a scratch file and compiles that together with
// AudioProcessor.swift and this file. Nothing here starts CoreAudio:
// AudioProcessor/BridgeDsp are plain objects.
//
// What this file attacks, on purpose:
//
//   * boundary instants (299/300 ms, 28 800/28 801 B, 19.999/20.000 s,
//     4.999/5.000 s, 999/1000 ms cooldown, 9.999/10.000 s idle log window);
//   * stale and reordered callbacks (a cancelled self-check window that still
//     delivers its completion after a client wake, a wake that times out after
//     a monitor start already failed, a second sleep round after the first);
//   * cancel / fuse paths (a failed wake, a timed-out wake, a self-check with
//     no tap callback must disable sleep for the rest of the session, and a
//     stale completion must not);
//   * notification storms (100 configuration notifications must merge into one
//     rebind, and none may slip in during the cooldown);
//   * carried odd bytes across profile changes and resets, compared block by
//     block against a directly driven AudioProcessor (the facade contract);
//   * concurrent setProfile from another thread while the audio path runs, and
//     the instance's state after the churn and a reset;
//   * pool ownership (a taken buffer must not be handed out twice, the limit
//     must cap retained buffers);
//   * disk / configuration failure for the profile hot switch (missing file,
//     corrupt or truncated JSON, unknown name, interrupted replacement, and
//     the atomic temp+rename swap the App uses).
//
// This harness does not prove audible behaviour, the orange microphone light,
// a real sleep/wake cycle or the 30 min soak; those need a deployed machine.
//
// Run via bridge/tests/run-adversarial-tests.sh.

import Foundation

@main
enum AdversarialBridgeHarness {
    private static var checks = 0
    private static var failures = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        checks += 1
        if ok {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)\(detail.isEmpty ? "" : " -- \(detail)")")
        }
    }

    // MARK: - Deterministic payloads

    /// Reproducible byte pattern; never random, so a failure is replayable.
    private static func pattern(_ count: Int, _ seed: UInt8) -> Data {
        var out = Data(capacity: count)
        var x = UInt32(seed) &* 2_654_435_761 &+ 12_345
        for _ in 0..<count {
            x = x &* 1_664_525 &+ 1_013_904_223
            out.append(UInt8(truncatingIfNeeded: x >> 24))
        }
        return out
    }

    private static func address(_ data: Data) -> Int? {
        data.withUnsafeBytes { raw in raw.baseAddress.map { Int(bitPattern: $0) } }
    }

    private static func firstDifference(_ a: Data, _ b: Data) -> Int? {
        let left = [UInt8](a)
        let right = [UInt8](b)
        let shared = min(left.count, right.count)
        for i in 0..<shared where left[i] != right[i] {
            return i
        }
        return left.count == right.count ? nil : shared
    }

    // MARK: - Idle-sleep state machine

    private static func shouldSleep(
        _ state: inout MonitorSleepState,
        now: TimeInterval,
        lastAudioAt: TimeInterval,
        monitorHealthy: Bool = true,
        outputEngineRunning: Bool = true,
        pendingFrames: Int64 = 0,
        inputConnected: Bool = true
    ) -> Bool {
        state.shouldSleep(
            now: now,
            lastAudioAt: lastAudioAt,
            monitorHealthy: monitorHealthy,
            outputEngineRunning: outputEngineRunning,
            pendingFrames: pendingFrames,
            inputConnected: inputConnected
        )
    }

    private static func monitorSleepCases() {
        // Default-off: the flag is the only switch. No input may change that.
        var disabled = MonitorSleepState(enabled: false)
        check(
            "disabled: no idle duration ever sleeps",
            !shouldSleep(&disabled, now: 10_000, lastAudioAt: 0)
                && !shouldSleep(&disabled, now: 1_000_000, lastAudioAt: 0)
        )
        check(
            "disabled: a wake request is a no-op",
            disabled.requestWake(now: 10_001) == .none
        )
        check(
            "disabled: no self-check window can open",
            !disabled.beginSelfCheck(now: 10_002)
        )

        // 20 s is the contract value; 19.999 s must still be awake.
        var boundary = MonitorSleepState(enabled: true)
        check(
            "boundary: 19.999 s idle does not sleep",
            !shouldSleep(&boundary, now: 19.999, lastAudioAt: 0)
        )
        check(
            "boundary: exactly 20 s idle sleeps",
            shouldSleep(&boundary, now: 20.0, lastAudioAt: 0)
        )
        check(
            "boundary: a sleeping machine never reports a second sleep",
            !shouldSleep(&boundary, now: 20.001, lastAudioAt: 0)
                && !shouldSleep(&boundary, now: 100_000, lastAudioAt: 0)
        )

        // Each entry guard alone must veto, and the veto must be re-evaluated
        // on the next tick rather than latched.
        var backlog = MonitorSleepState(enabled: true)
        check(
            "guard: one pending frame blocks sleep",
            !shouldSleep(&backlog, now: 1000, lastAudioAt: 0, pendingFrames: 1)
        )
        check(
            "guard: zero pending frames sleeps once the window is elapsed",
            shouldSleep(&backlog, now: 1000, lastAudioAt: 0, pendingFrames: 0)
        )
        var renderedAhead = MonitorSleepState(enabled: true)
        check(
            "guard: rendered-ahead frames (negative backlog) do not block sleep",
            shouldSleep(&renderedAhead, now: 1000, lastAudioAt: 0, pendingFrames: -5)
        )
        var unhealthy = MonitorSleepState(enabled: true)
        check(
            "guard: a monitor that never delivered blocks sleep",
            !shouldSleep(&unhealthy, now: 1000, lastAudioAt: 0, monitorHealthy: false)
        )
        var engineDown = MonitorSleepState(enabled: true)
        check(
            "guard: a stopped output engine blocks sleep",
            !shouldSleep(&engineDown, now: 1000, lastAudioAt: 0, outputEngineRunning: false)
        )
        var noInput = MonitorSleepState(enabled: true)
        check(
            "guard: a missing input source blocks sleep",
            !shouldSleep(&noInput, now: 1000, lastAudioAt: 0, inputConnected: false)
        )
        var lateDrain = MonitorSleepState(enabled: true)
        check(
            "guard: an elapsed window with pending audio stays awake",
            !shouldSleep(&lateDrain, now: 100, lastAudioAt: 0, pendingFrames: 4800)
        )
        check(
            "guard: the same machine sleeps on the tick after the backlog drains",
            shouldSleep(&lateDrain, now: 101, lastAudioAt: 0, pendingFrames: 0)
        )

        // Wake de-duplication: a burst of PCM chunks must schedule one start.
        var waking = MonitorSleepState(enabled: true)
        _ = shouldSleep(&waking, now: 20, lastAudioAt: 0)
        check(
            "wake: the first request asks for a monitor start",
            waking.requestWake(now: 20.1) == .startMonitor
        )
        check(
            "wake: a second request while waking is de-duplicated",
            waking.requestWake(now: 20.2) == .none
        )
        check(
            "wake: a third request while waking is de-duplicated",
            waking.requestWake(now: 20.3) == .none
        )
        waking.finishWake(succeeded: true)
        check(
            "wake: a stale timeout poll after a successful wake is ignored",
            !waking.wakeTimedOut(now: 40.0)
        )
        check(
            "wake: a successful wake keeps the machine awake",
            !shouldSleep(&waking, now: 39.9, lastAudioAt: 20.1)
        )
        check(
            "wake: the idle window restarts from the audio that caused the wake",
            shouldSleep(&waking, now: 40.1, lastAudioAt: 20.1)
        )

        // Wake failure fuses the session.
        var failedWake = MonitorSleepState(enabled: true)
        _ = shouldSleep(&failedWake, now: 20, lastAudioAt: 0)
        check(
            "wake failure: the request asks for a monitor start",
            failedWake.requestWake(now: 20.1) == .startMonitor
        )
        failedWake.finishWake(succeeded: false)
        check(
            "wake failure: sleep stays disabled for the rest of the session",
            !shouldSleep(&failedWake, now: 1_000_000, lastAudioAt: 0)
        )
        check(
            "wake failure: no further wake request is produced",
            failedWake.requestWake(now: 1_000_001) == .none
        )
        check(
            "wake failure: the idle self-check is refused after the fuse",
            !failedWake.beginSelfCheck(now: 1_000_002)
        )

        // Wake timeout, decided on the audio queue at 20 ms intervals.
        var timedOut = MonitorSleepState(enabled: true)
        _ = shouldSleep(&timedOut, now: 30, lastAudioAt: 0)
        check(
            "wake timeout: the request asks for a monitor start",
            timedOut.requestWake(now: 30) == .startMonitor
        )
        check(
            "wake timeout: not reported 1 ms before the 2 s bound",
            !timedOut.wakeTimedOut(now: 31.999)
        )
        check(
            "wake timeout: reported exactly at the 2 s bound",
            timedOut.wakeTimedOut(now: 32.0)
        )
        // The production poll (startPrerollPolling) fuses on the same tick it
        // sees the timeout; `wakeTimedOut` itself is a pure query and must not
        // fuse, so the fuse is driven here exactly as the audio queue does it.
        timedOut.finishWake(succeeded: false)
        check(
            "wake timeout: the timeout poll fuses the session",
            timedOut.fused
        )
        check(
            "wake timeout: a fused session cannot report the timeout twice",
            !timedOut.wakeTimedOut(now: 40.0)
        )
        check(
            "wake timeout: the session never sleeps again",
            !shouldSleep(&timedOut, now: 1_000_000, lastAudioAt: 0)
        )

        // Self-check windows: stale completion must not poison a live session.
        var awakeCheck = MonitorSleepState(enabled: true)
        check(
            "self-check: refused while the machine is awake",
            !awakeCheck.beginSelfCheck(now: 5)
        )

        var healthyCheck = MonitorSleepState(enabled: true)
        _ = shouldSleep(&healthyCheck, now: 20, lastAudioAt: 0)
        check(
            "self-check: opens from sleeping",
            healthyCheck.beginSelfCheck(now: 20.5)
        )
        check(
            "self-check: a second window cannot open while one is running",
            !healthyCheck.beginSelfCheck(now: 20.55)
        )
        check(
            "self-check: a delivered tap with idle audio returns to sleep",
            healthyCheck.finishSelfCheck(tapDelivered: true, now: 21.0, lastAudioAt: 0)
        )
        check(
            "wake timeout: a leftover poll while sleeping is ignored",
            !healthyCheck.wakeTimedOut(now: 100)
        )
        check(
            "self-check: the new sleep round needs a fresh wake",
            healthyCheck.requestWake(now: 21.1) == .startMonitor
        )

        var busyCheck = MonitorSleepState(enabled: true)
        _ = shouldSleep(&busyCheck, now: 20, lastAudioAt: 0)
        _ = busyCheck.beginSelfCheck(now: 20.5)
        check(
            "self-check: a delivered tap with fresh audio keeps the session awake",
            !busyCheck.finishSelfCheck(tapDelivered: true, now: 25.0, lastAudioAt: 24.5)
        )
        check(
            "self-check: that session is not fused",
            !shouldSleep(&busyCheck, now: 41.9, lastAudioAt: 24.5)
        )
        check(
            "self-check: that session sleeps again after the idle window",
            shouldSleep(&busyCheck, now: 44.5, lastAudioAt: 24.5)
        )

        var silentCheck = MonitorSleepState(enabled: true)
        _ = shouldSleep(&silentCheck, now: 20, lastAudioAt: 0)
        _ = silentCheck.beginSelfCheck(now: 20.5)
        check(
            "self-check: a missing tap callback reports failure",
            !silentCheck.finishSelfCheck(tapDelivered: false, now: 21.5, lastAudioAt: 0)
        )
        check(
            "self-check: a missing tap callback fuses the session",
            !shouldSleep(&silentCheck, now: 1_000_000, lastAudioAt: 0)
        )

        // The timer was cancelled, but its handler was already enqueued when a
        // PCM block arrived. That late completion must not fuse the session.
        var staleCheck = MonitorSleepState(enabled: true)
        _ = shouldSleep(&staleCheck, now: 20, lastAudioAt: 0)
        check(
            "stale self-check: the window opens",
            staleCheck.beginSelfCheck(now: 20.5)
        )
        check(
            "stale self-check: a PCM block leaves the window",
            staleCheck.requestWake(now: 21.0) == .leaveSelfCheck
        )
        check(
            "stale self-check: leaving is a one-shot transition",
            staleCheck.requestWake(now: 21.05) == .none
        )
        check(
            "stale self-check: the late completion reports no sleep",
            !staleCheck.finishSelfCheck(tapDelivered: false, now: 21.1, lastAudioAt: 21.0)
        )
        check(
            "stale self-check: a stale timeout poll is ignored after leaving",
            !staleCheck.wakeTimedOut(now: 100)
        )
        check(
            "stale self-check: the late completion must not fuse the session",
            shouldSleep(&staleCheck, now: 41.0, lastAudioAt: 21.0)
        )

        var noWindow = MonitorSleepState(enabled: true)
        _ = shouldSleep(&noWindow, now: 20, lastAudioAt: 0)
        check(
            "self-check: a completion without an open window reports no new round",
            !noWindow.finishSelfCheck(tapDelivered: true, now: 21.0, lastAudioAt: 0)
        )

        var wakingCheck = MonitorSleepState(enabled: true)
        _ = shouldSleep(&wakingCheck, now: 20, lastAudioAt: 0)
        _ = wakingCheck.requestWake(now: 20.1)
        check(
            "self-check: refused while a wake is in flight",
            !wakingCheck.beginSelfCheck(now: 20.2)
        )
    }

    // MARK: - Pre-roll gate

    private static func prerollGateCases() {
        var unarmed = PrerollGate()
        check(
            "pre-roll: an unarmed gate passes a small chunk",
            unarmed.admit(bytes: 3, tapDelivered: false, now: 0) == .pass
        )
        check(
            "pre-roll: an unarmed gate passes an oversized chunk",
            unarmed.admit(bytes: 1_000_000, tapDelivered: false, now: 0) == .pass
        )
        check(
            "pre-roll: an unarmed gate does not release on a tap callback",
            unarmed.admit(bytes: 10, tapDelivered: true, now: 0) == .pass
        )

        var holding = PrerollGate()
        holding.arm(now: 10)
        check(
            "pre-roll: the first chunk under both caps is held",
            holding.admit(bytes: 1, tapDelivered: false, now: 10.0) == .hold
        )
        check(
            "pre-roll: a second chunk under both caps is held",
            holding.admit(bytes: 2, tapDelivered: false, now: 10.1) == .hold
        )
        check(
            "pre-roll: a tap callback releases the buffered audio",
            holding.admit(bytes: 3, tapDelivered: true, now: 10.2) == .release(.tapDelivered)
        )

        var timeCap = PrerollGate()
        timeCap.arm(now: 0)
        check(
            "pre-roll time cap: 299 ms still holds",
            timeCap.admit(bytes: 100, tapDelivered: false, now: 0.299) == .hold
        )
        check(
            "pre-roll time cap: 300 ms releases instead of dropping",
            timeCap.admit(bytes: 100, tapDelivered: false, now: 0.3) == .release(.timeout)
        )

        var byteCap = PrerollGate()
        byteCap.arm(now: 0)
        check(
            "pre-roll byte cap: exactly 28 800 B still holds",
            byteCap.admit(bytes: 28_800, tapDelivered: false, now: 0) == .hold
        )
        check(
            "pre-roll byte cap: one byte past the cap releases",
            byteCap.admit(bytes: 1, tapDelivered: false, now: 0) == .release(.cap)
        )

        var oversized = PrerollGate()
        oversized.arm(now: 0)
        check(
            "pre-roll byte cap: a single oversized chunk releases",
            oversized.admit(bytes: 28_801, tapDelivered: false, now: 0) == .release(.cap)
        )

        var precedence = PrerollGate()
        precedence.arm(now: 0)
        check(
            "pre-roll precedence: a sub-cap chunk inside the window holds",
            precedence.admit(bytes: 2, tapDelivered: false, now: 0.29) == .hold
        )
        check(
            "pre-roll precedence: the expired window wins over the byte cap",
            precedence.admit(bytes: 28_800, tapDelivered: false, now: 0.3) == .release(.timeout)
        )

        var tapFirst = PrerollGate()
        tapFirst.arm(now: 0)
        check(
            "pre-roll precedence: tap delivery wins over an expired window",
            tapFirst.admit(bytes: 10, tapDelivered: true, now: 5.0) == .release(.tapDelivered)
        )

        var rearm = PrerollGate()
        rearm.arm(now: 0)
        check(
            "pre-roll re-arm: the first round holds near the cap",
            rearm.admit(bytes: 20_000, tapDelivered: false, now: 0.05) == .hold
        )
        rearm.arm(now: 5)
        check(
            "pre-roll re-arm: a new round starts from zero buffered bytes",
            rearm.admit(bytes: 20_000, tapDelivered: false, now: 5.05) == .hold
        )
        check(
            "pre-roll re-arm: the new round holds exactly at the cap",
            rearm.admit(bytes: 8_800, tapDelivered: false, now: 5.1) == .hold
        )
        check(
            "pre-roll re-arm: the new round releases one byte past the cap",
            rearm.admit(bytes: 1, tapDelivered: false, now: 5.1) == .release(.cap)
        )

        var disarmed = PrerollGate()
        disarmed.arm(now: 0)
        _ = disarmed.admit(bytes: 5, tapDelivered: false, now: 0)
        disarmed.disarm()
        check(
            "pre-roll: disarm returns the gate to pass-through",
            disarmed.admit(bytes: 1_000_000, tapDelivered: false, now: 0.01) == .pass
        )

        var emptyReads = PrerollGate()
        emptyReads.arm(now: 0)
        var emptyAlwaysHeld = true
        for i in 0..<50 {
            if emptyReads.admit(bytes: 0, tapDelivered: false, now: 0.002 * Double(i)) != .hold {
                emptyAlwaysHeld = false
            }
        }
        check(
            "pre-roll: empty reads neither trip a cap nor advance the accounting",
            emptyAlwaysHeld
        )
        check(
            "pre-roll: empty reads still release when the window expires",
            emptyReads.admit(bytes: 0, tapDelivered: false, now: 0.3) == .release(.timeout)
        )

        var lateChunk = PrerollGate()
        lateChunk.arm(now: 100)
        check(
            "pre-roll: the window is anchored at arm time, not at the first chunk",
            lateChunk.admit(bytes: 10, tapDelivered: false, now: 100.5) == .release(.timeout)
        )
    }

    // MARK: - Pre-roll release window

    private static func releasePlan(
        _ buffered: [Int],
        _ current: Int
    ) -> (keep: Int, dropped: Int) {
        let plan = PrerollGate.releasePlan(
            bufferedBytes: buffered,
            currentBytes: current
        )
        return (plan.keepCount, plan.droppedBytes)
    }

    private static func prerollReleaseCases() {
        // The two gate caps decide *when* a release happens; the release plan
        // decides how much still reaches the player. Everything above the
        // newest window is dropped from the oldest end, because that audio is
        // furthest behind the live edge.
        check(
            "release window: an empty release drops nothing",
            releasePlan([], 0) == (0, 0)
        )
        check(
            "release window: a release under the window keeps every chunk",
            releasePlan([960, 960], 960) == (2, 0)
        )
        check(
            "release window: exactly the window keeps every chunk",
            releasePlan([PrerollGate.releaseWindowBytes - 1_920], 1_920) == (1, 0)
        )
        let overByOne = PrerollGate.releaseWindowBytes - 1_920 + 1
        check(
            "release window: one byte over drops the oldest chunk",
            releasePlan([overByOne], 1_920) == (0, overByOne)
        )
        check(
            "release window: a 300 ms timeout release keeps the newest 200 ms",
            releasePlan(Array(repeating: 1_920, count: 15), 0) == (10, 9_600)
        )
        check(
            "release window: a release tripped by a chunk counts that chunk",
            releasePlan(Array(repeating: 1_920, count: 15), 1_920) == (9, 11_520)
        )
        check(
            "release window: two coalesced reads keep only the live one",
            releasePlan([16_384], 16_384) == (0, 16_384)
        )
        check(
            "release window: a live chunk larger than the window is never split",
            releasePlan([1_920], PrerollGate.releaseWindowBytes + 2) == (0, 1_920)
        )
        check(
            "release window: only the newest contiguous chunks are kept",
            releasePlan([100, 100, 100], PrerollGate.releaseWindowBytes - 100) == (1, 200)
        )
        check(
            "release window: the window stays below the 320 ms drop threshold",
            Double(PrerollGate.releaseWindowBytes)
                / Double(PrerollGate.pcmBytesPerMillisecond) < 320.0,
            "window=\(PrerollGate.releaseWindowBytes) B"
        )
        check(
            "release window: 200 ms is exactly the documented byte count",
            PrerollGate.releaseWindowBytes
                == Int(200)
                    * PrerollGate.pcmBytesPerMillisecond
        )
    }

    // MARK: - Configuration-change / self-check / queue-log policies

    private static func policyCases() {
        check(
            "config change: accepted at the cooldown boundary",
            shouldAcceptMonitorConfigChange(
                now: 10.0,
                lastArmedAt: 9.0,
                engineHealthy: true,
                mode: .awake,
                pending: false,
                cooldown: 1.0
            )
        )
        check(
            "config change: refused one millisecond before the cooldown",
            !shouldAcceptMonitorConfigChange(
                now: 9.999,
                lastArmedAt: 9.0,
                engineHealthy: true,
                mode: .awake,
                pending: false,
                cooldown: 1.0
            )
        )
        check(
            "config change: refused while a rebind is pending",
            !shouldAcceptMonitorConfigChange(
                now: 100,
                lastArmedAt: 0,
                engineHealthy: true,
                mode: .awake,
                pending: true,
                cooldown: 1.0
            )
        )
        check(
            "config change: refused while the engine is unhealthy",
            !shouldAcceptMonitorConfigChange(
                now: 100,
                lastArmedAt: 0,
                engineHealthy: false,
                mode: .awake,
                pending: false,
                cooldown: 1.0
            )
        )
        let sleepingModes: [(String, MonitorSleepState.Mode)] = [
            ("sleeping", .sleeping),
            ("waking", .waking),
            ("selfChecking", .selfChecking),
        ]
        for (name, mode) in sleepingModes {
            check(
                "config change: refused while \(name)",
                !shouldAcceptMonitorConfigChange(
                    now: 100,
                    lastArmedAt: 0,
                    engineHealthy: true,
                    mode: mode,
                    pending: false,
                    cooldown: 1.0
                )
            )
        }
        check(
            "config change: the first event of a never-armed monitor is accepted",
            shouldAcceptMonitorConfigChange(
                now: 1000,
                lastArmedAt: 0,
                engineHealthy: true,
                mode: .awake,
                pending: false,
                cooldown: 1.0
            )
        )

        // Notification storm: the observer must merge, not amplify.
        var accepted = 0
        var pending = false
        var armedAt = 0.0
        for i in 0..<100 {
            let now = 10.0 + Double(i) / 1000.0
            if shouldAcceptMonitorConfigChange(
                now: now,
                lastArmedAt: armedAt,
                engineHealthy: true,
                mode: .awake,
                pending: pending,
                cooldown: 1.0
            ) {
                accepted += 1
                pending = true
                armedAt = now
            }
        }
        check(
            "config change: a 100-notification storm merges into one rebind",
            accepted == 1
        )

        pending = false
        var lateAccepts = 0
        for i in 0..<100 {
            let now = 10.5 + Double(i) / 1000.0
            if shouldAcceptMonitorConfigChange(
                now: now,
                lastArmedAt: armedAt,
                engineHealthy: true,
                mode: .awake,
                pending: pending,
                cooldown: 1.0
            ) {
                lateAccepts += 1
                pending = true
            }
        }
        check(
            "config change: a second storm inside the cooldown is refused",
            lateAccepts == 0
        )
        check(
            "config change: an event after the cooldown is accepted again",
            shouldAcceptMonitorConfigChange(
                now: 11.0,
                lastArmedAt: 10.0,
                engineHealthy: true,
                mode: .awake,
                pending: false,
                cooldown: 1.0
            )
        )

        check(
            "idle self-check: runs while sleeping and idle",
            shouldRunIdleSelfCheck(
                now: 100,
                lastCheckAt: 95,
                mode: .sleeping,
                pending: false,
                healthy: true,
                interval: 5.0
            )
        )
        check(
            "idle self-check: refused one millisecond before the interval",
            !shouldRunIdleSelfCheck(
                now: 99.999,
                lastCheckAt: 95,
                mode: .sleeping,
                pending: false,
                healthy: true,
                interval: 5.0
            )
        )
        for (name, mode) in sleepingModes where name != "sleeping" {
            check(
                "idle self-check: refused while \(name)",
                !shouldRunIdleSelfCheck(
                    now: 1000,
                    lastCheckAt: 0,
                    mode: mode,
                    pending: false,
                    healthy: true,
                    interval: 5.0
                )
            )
        }
        check(
            "idle self-check: refused while a rebind is pending",
            !shouldRunIdleSelfCheck(
                now: 1000,
                lastCheckAt: 0,
                mode: .sleeping,
                pending: true,
                healthy: true,
                interval: 5.0
            )
        )
        check(
            "idle self-check: refused while the engine is unhealthy",
            !shouldRunIdleSelfCheck(
                now: 1000,
                lastCheckAt: 0,
                mode: .sleeping,
                pending: false,
                healthy: false,
                interval: 5.0
            )
        )
        check(
            "idle self-check: the first event of a session runs immediately",
            shouldRunIdleSelfCheck(
                now: 1000,
                lastCheckAt: 0,
                mode: .sleeping,
                pending: false,
                healthy: true,
                interval: 5.0
            )
        )

        check(
            "queue log: prints while audio flows",
            shouldLogQueueLine(idleSeconds: 0, queueMs: 0, silenceAfter: 10)
        )
        check(
            "queue log: prints just before the silence window",
            shouldLogQueueLine(idleSeconds: 9.999, queueMs: 0, silenceAfter: 10)
        )
        check(
            "queue log: prints exactly at the silence boundary",
            shouldLogQueueLine(idleSeconds: 10.0, queueMs: 0, silenceAfter: 10)
        )
        check(
            "queue log: silences the idle zero line past the window",
            !shouldLogQueueLine(idleSeconds: 10.001, queueMs: 0, silenceAfter: 10)
        )
        check(
            "queue log: a sub-millisecond backlog would print as 0 ms and stays silent",
            !shouldLogQueueLine(idleSeconds: 3600, queueMs: 0.4, silenceAfter: 10)
        )
        check(
            "queue log: a real idle backlog still prints",
            shouldLogQueueLine(idleSeconds: 3600, queueMs: 1, silenceAfter: 10)
        )
        check(
            "queue log: a large backlog still prints",
            shouldLogQueueLine(idleSeconds: 3600, queueMs: 320, silenceAfter: 10)
        )
        check(
            "queue log: a transient negative backlog still prints",
            shouldLogQueueLine(idleSeconds: 3600, queueMs: -5, silenceAfter: 10)
        )
        check(
            "queue log: the caller's silence window is honoured, not a hardcoded 10 s",
            !shouldLogQueueLine(idleSeconds: 5, queueMs: 0, silenceAfter: 3)
        )

        let frameRequests = [0, 1, 2, 3, 1023, 1024, 1025, 1920, 4095, 4096, 44_100, 65_536]
        var capacityOk = true
        var capacityDetail = ""
        for frames in frameRequests {
            let capacity = bufferPoolCapacityFrames(frames)
            let powerOfTwo = capacity > 0 && (capacity & (capacity - 1)) == 0
            if !powerOfTwo || capacity < 1024 || capacity < frames {
                capacityOk = false
                capacityDetail += " frames=\(frames)->\(capacity)"
            }
        }
        check(
            "pool capacity: a power of two, at least 1024, never below the request",
            capacityOk,
            capacityDetail
        )
        var monotonic = true
        var previousCapacity = 0
        for frames in stride(from: 0, through: 70_000, by: 97) {
            let capacity = Int(bufferPoolCapacityFrames(frames))
            if capacity < previousCapacity {
                monotonic = false
            }
            previousCapacity = capacity
        }
        check("pool capacity: monotonic across the frame range", monotonic)
    }

    // MARK: - Reusable buffer pool

    private static func poolCases() {
        var empty = ReusablePool<NSNumber>(limit: 3)
        check("pool: an empty pool hands out nothing", empty.take(where: { _ in true }) == nil)

        var fifo = ReusablePool<NSNumber>(limit: 3)
        let one = NSNumber(value: 1)
        let two = NSNumber(value: 2)
        let three = NSNumber(value: 3)
        fifo.give(one)
        fifo.give(two)
        fifo.give(three)
        let first = fifo.take(where: { _ in true })
        let second = fifo.take(where: { _ in true })
        let third = fifo.take(where: { _ in true })
        check(
            "pool: three gives hand out three distinct buffers",
            first != nil && second != nil && third != nil
                && first !== second && second !== third && first !== third
        )
        check(
            "pool: a taken buffer is no longer in the pool",
            fifo.take(where: { _ in true }) == nil
        )

        var selective = ReusablePool<NSNumber>(limit: 3)
        selective.give(NSNumber(value: 10))
        selective.give(NSNumber(value: 20))
        selective.give(NSNumber(value: 30))
        let twenty = selective.take(where: { $0.intValue == 20 })
        check("pool: take honours the predicate", twenty?.intValue == 20)
        check(
            "pool: a predicate match is removed",
            selective.take(where: { $0.intValue == 20 }) == nil
        )
        let remainingA = selective.take(where: { _ in true })
        let remainingB = selective.take(where: { _ in true })
        check(
            "pool: non-matching buffers stay available",
            remainingA != nil && remainingB != nil
                && selective.take(where: { _ in true }) == nil
        )

        var bounded = ReusablePool<NSNumber>(limit: 2)
        for i in 0..<10 {
            bounded.give(NSNumber(value: i))
        }
        var drained = 0
        while bounded.take(where: { _ in true }) != nil {
            drained += 1
        }
        check("pool: the limit caps how many buffers are retained", drained == 2)

        var refill = ReusablePool<NSNumber>(limit: 1)
        let held = NSNumber(value: 100)
        refill.give(held)
        check("pool: a give/take round trip returns the same object",
              refill.take(where: { _ in true }) === held)
        let replacement = NSNumber(value: 200)
        refill.give(replacement)
        check(
            "pool: a give after a take refills the pool",
            refill.take(where: { _ in true }) === replacement
        )
    }

    // MARK: - DSP facade

    private struct DspStep {
        var profiles: [AudioProfile]
        var bytes: Int
        var seed: UInt8
    }

    private static func step(_ bytes: Int, _ seed: UInt8) -> DspStep {
        DspStep(profiles: [], bytes: bytes, seed: seed)
    }

    private static func switching(
        _ bytes: Int,
        _ seed: UInt8,
        _ profiles: AudioProfile...
    ) -> DspStep {
        DspStep(profiles: profiles, bytes: bytes, seed: seed)
    }

    /// Drive the facade and a directly constructed AudioProcessor with the same
    /// profile switches and the same chunks; every returned block must match
    /// byte for byte and be a whole number of PCM16 samples.
    private static func runDspScript(_ label: String, _ steps: [DspStep]) {
        let facade = BridgeDsp(profile: .off)
        let direct = AudioProcessor(profile: .off)
        var produced = 0
        var problem: String?
        for (index, item) in steps.enumerated() {
            for profile in item.profiles {
                facade.setProfile(profile)
                direct.setProfile(profile)
            }
            let chunk = pattern(item.bytes, item.seed)
            let fromFacade = facade.process(chunk)
            let fromDirect = direct.process(chunk)
            produced += fromFacade.count
            if problem == nil {
                if fromFacade != fromDirect {
                    let at = firstDifference(fromFacade, fromDirect).map { String($0) } ?? "length"
                    problem = "block \(index) (\(item.bytes) B, profiles "
                        + "\(item.profiles.map { $0.rawValue })) differs at byte \(at): "
                        + "facade \(fromFacade.count) B, direct \(fromDirect.count) B"
                } else if fromFacade.count % 2 != 0 {
                    problem = "block \(index) returned an odd byte count \(fromFacade.count)"
                }
            }
        }
        check(label, problem == nil && produced > 0, problem ?? (produced == 0 ? "no audio" : ""))
    }

    private static func dspFacadeCases() {
        // `.off` carry: the trailing byte is held, so the per-block outputs
        // concatenate to the input without its last byte.
        do {
            let facade = BridgeDsp(profile: .off)
            let first = facade.process(pattern(3, 1))
            let second = facade.process(pattern(8, 2))
            let input = pattern(3, 1) + pattern(8, 2)
            check(
                "facade .off: fragmented reads concatenate to the input minus its last byte",
                first + second == input.dropLast()
            )
            check(
                "facade .off: the last byte is held, not emitted twice",
                first + second != input && first.count == 2 && second.count == 8
            )
        }

        runDspScript(
            "facade matches direct: .off 3 B then 8 B",
            [step(3, 11), step(8, 12)]
        )
        runDspScript(
            "facade matches direct: redundant .off setProfile between odd and even chunks",
            [step(3, 13), switching(8, 14, .off)]
        )
        runDspScript(
            "facade matches direct: .off to .shirt across a carried byte",
            [step(3, 15), switching(8, 16, .shirt)]
        )
        runDspScript(
            "facade matches direct: .shirt warm-up with an odd 1921 B chunk inside",
            [switching(1920, 21, .shirt), switching(1920, 22, .shirt), switching(1921, 23, .shirt),
             switching(1920, 24, .shirt)]
        )
        runDspScript(
            "facade matches direct: .shirt to .off across a carried byte",
            [switching(1920, 31, .shirt), switching(1921, 32, .shirt), switching(1920, 33, .off),
             switching(3, 34, .off), switching(8, 35, .off)]
        )
        runDspScript(
            "facade matches direct: .off .shirt .off .shirt with odd chunks",
            [step(3, 41), switching(7, 42, .shirt), switching(3, 43, .off), switching(9, 44, .shirt),
             switching(1920, 45, .shirt), switching(1920, 46, .off), switching(1921, 47, .off),
             switching(1920, 48, .off)]
        )
        runDspScript(
            "facade matches direct: empty chunks between odd chunks",
            [step(3, 51), step(0, 52), step(8, 53), step(0, 54), step(0, 55),
             step(1920, 56)]
        )
        runDspScript(
            "facade matches direct: back-to-back profile switches before one block",
            [step(1920, 61), switching(1920, 62, .shirt, .off, .close),
             switching(1920, 63, .far, .far), switching(1920, 64, .off)]
        )

        // Deterministic mixed stream: 400 blocks, sizes cycling through odd and
        // even reads, a profile switch every 17 blocks.
        var fuzz: [DspStep] = []
        let sizes = [1, 2, 3, 7, 63, 191, 1919, 1920, 1921, 4096, 16_384]
        let switches: [[AudioProfile]] = [
            [], [], [.shirt], [], [.off], [.far], [], [.close], [.off], [],
            [.shirt], [.off], [], [.close], [], [.shirt], [], [.off], [],
            [.shirt, .off],
        ]
        for i in 0..<400 {
            let size = sizes[(i * 7 + 3) % sizes.count]
            let profiles = (i % 17 == 0) ? switches[(i / 17) % switches.count] : []
            fuzz.append(DspStep(profiles: profiles, bytes: size, seed: UInt8(truncatingIfNeeded: i)))
        }
        runDspScript("facade matches direct: 400 mixed chunks with profile switches", fuzz)

        // Zero-copy fast path and the "any setProfile must be seen" rule.
        do {
            let facade = BridgeDsp(profile: .off)
            let chunk = pattern(1920, 71)
            let out = facade.process(chunk)
            check(
                "facade .off: an aligned block with no pending change is returned without copying",
                out == chunk && address(out) == address(chunk)
            )
            facade.setProfile(.off)
            let chunk2 = pattern(1920, 72)
            let out2 = facade.process(chunk2)
            check(
                "facade: a setProfile call forces the next block through the processor",
                out2 == chunk2 && address(out2) != address(chunk2)
            )
        }

        // A carried byte must force the next aligned .off block through the
        // processor as well, so the pair is byte-exact.
        do {
            let facade = BridgeDsp(profile: .off)
            _ = facade.process(pattern(3, 81))
            let chunk = pattern(1920, 82)
            let out = facade.process(chunk)
            let expected = (pattern(3, 81) + chunk).dropFirst(2).dropLast(1)
            check(
                "facade .off: a carried byte is spliced into the next aligned block",
                out == expected
            )
        }

        // reset() must restore fresh-instance equivalence in the middle of a
        // carried odd byte.
        do {
            let facade = BridgeDsp(profile: .off)
            _ = facade.process(pattern(3, 91))
            facade.reset()
            let chunk = pattern(8, 92)
            let out = facade.process(chunk)
            let fresh = BridgeDsp(profile: .off)
            let freshOut = fresh.process(chunk)
            check(
                "facade reset: clears the carry so the next block is the input itself",
                out == chunk && out == freshOut
            )
        }

        // reset() after a warm active profile must match a brand-new instance.
        do {
            let facade = BridgeDsp(profile: .shirt)
            _ = facade.process(pattern(1920, 93))
            _ = facade.process(pattern(1920, 94))
            facade.reset()
            let chunk = pattern(1920, 95)
            let out = facade.process(chunk)
            let fresh = BridgeDsp(profile: .shirt)
            let freshOut = fresh.process(chunk)
            check(
                "facade reset: a warm active profile behaves like a fresh instance",
                out == freshOut && !out.isEmpty
            )
        }

        // Non-vacuity control: the active profiles really change the bytes.
        do {
            let facade = BridgeDsp(profile: .shirt)
            let chunk = pattern(1920, 96)
            var changed = false
            for _ in 0..<3 where facade.process(chunk) != chunk {
                changed = true
            }
            check("facade: .shirt output differs from the raw input", changed)
        }

        // Concurrency: setProfile is documented as safe from any thread while
        // the audio queue runs process(). After the churn the instance must
        // behave like a fresh one at the last requested profile.
        do {
            let facade = BridgeDsp(profile: .off)
            let profiles: [AudioProfile] = [.off, .shirt, .close, .far]
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for i in 0..<240 {
                    _ = facade.process(pattern(1920, UInt8(truncatingIfNeeded: i)))
                }
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for i in 0..<600 {
                    facade.setProfile(profiles[i % profiles.count])
                }
                group.leave()
            }
            group.wait()

            // Quiesce: apply whatever profile is pending, then reset.
            facade.setProfile(.shirt)
            _ = facade.process(Data())
            facade.reset()
            let chunk = pattern(1920, 97)
            let out = facade.process(chunk)
            let fresh = BridgeDsp(profile: .shirt)
            let freshOut = fresh.process(chunk)
            check(
                "facade: concurrent setProfile/process leaves a consistent instance after reset",
                out == freshOut && !out.isEmpty
            )
        }
    }

    // MARK: - Profile file reload (disk / configuration failure)

    private static func profileFileCases() {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("adversarial-profile-\(UUID().uuidString)")
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let path = root.appendingPathComponent("audio_profile.json").path
        let tempPath = root.appendingPathComponent("audio_profile.json.tmp").path

        func put(_ contents: String, at destination: String) {
            try? Data(contents.utf8).write(to: URL(fileURLWithPath: destination))
        }
        func replaceAtomically(_ contents: String) -> Int32 {
            put(contents, at: tempPath)
            return rename(tempPath, path)
        }

        check(
            "profile file: a missing file yields nil",
            readProfileFile(path) == nil
        )

        put("{\"profile\":\"shirt\"}", at: path)
        check(
            "profile file: a valid profile is read back",
            readProfileFile(path) == .shirt
        )

        put("{\"profile\":\"SHIRT\"}", at: path)
        check(
            "profile file: the name is case-insensitive",
            readProfileFile(path) == .shirt
        )

        put("{\"profile\":\"loud\"}", at: path)
        check(
            "profile file: an unknown name yields nil (the last profile survives)",
            readProfileFile(path) == nil
        )

        put("{\"profile\":3}", at: path)
        check(
            "profile file: a non-string value yields nil",
            readProfileFile(path) == nil
        )

        put("{\"profile\":", at: path)
        check(
            "profile file: truncated JSON yields nil",
            readProfileFile(path) == nil
        )

        put("", at: path)
        check(
            "profile file: an empty file yields nil",
            readProfileFile(path) == nil
        )

        put("{\"profile\":\"far\"}", at: path)
        check(
            "profile file: an atomic temp+rename swap is read back",
            replaceAtomically("{\"profile\":\"close\"}") == 0
                && readProfileFile(path) == .close
        )

        check(
            "profile file: an interrupted replacement yields nil, not a half profile",
            replaceAtomically("{\"profile\":\"clo") == 0
                && readProfileFile(path) == nil
        )
    }

    // MARK: - Entry point

    static func main() {
        print("== idle-sleep state machine ==")
        monitorSleepCases()
        print("== pre-roll gate ==")
        prerollGateCases()
        print("== pre-roll release window ==")
        prerollReleaseCases()
        print("== policies ==")
        policyCases()
        print("== buffer pool ==")
        poolCases()
        print("== dsp facade ==")
        dspFacadeCases()
        print("== profile file reload ==")
        profileFileCases()
        print("")
        print("checks: \(checks), failures: \(failures)")
        if failures == 0 {
            print("ADVERSARIAL HARNESS PASS")
            exit(0)
        }
        print("ADVERSARIAL HARNESS FAIL (\(failures) of \(checks))")
        exit(1)
    }
}
