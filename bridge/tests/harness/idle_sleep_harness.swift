// Offline harness for the readback monitor's idle-sleep state machine, the
// pre-roll gate and the idle self-check / configuration-change gates.
//
// Compiled together with harness_support.swift and the declarations extracted
// from bridge/main.swift. Only Foundation and Darwin are linked: nothing here
// starts CoreAudio, opens an audio device, creates a socket or launches the
// helper process.
//
// Run via bridge/tests/run-harness-extra-tests.sh.

import Foundation
import Darwin

@main
enum IdleSleepHarness {
    // MARK: - Helpers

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

    // MARK: - Constants

    private static func constantsCases() {
        expectEqual(
            "default idle sleep window is 20 s",
            monitorIdleSleepSeconds, 20.0
        )
        expectEqual(
            "default pre-roll time cap is 300 ms",
            monitorPrerollCapSeconds, 0.3
        )
        expectEqual(
            "default pre-roll byte cap is 28 800 B",
            monitorPrerollCapBytes, 28_800
        )
        expectEqual(
            "default wake timeout is 2 s",
            monitorWakeTimeoutSeconds, 2.0
        )
        expectEqual(
            "default self-check window is 1 s",
            monitorSelfCheckSeconds, 1.0
        )
        expectEqual(
            "default self-check poll is 50 ms",
            monitorSelfCheckPollSeconds, 0.05
        )
        expectEqual(
            "default self-check interval is 5 s",
            monitorSelfCheckInterval, 5.0
        )
        expectEqual(
            "default config rebind cooldown is 1 s",
            monitorConfigRebindCooldown, 1.0
        )
        expectEqual(
            "default queue-log silence window is 10 s",
            idleQueueLogSilenceSeconds, 10.0
        )
        expectEqual(
            "pre-roll release window is 19 200 B (200 ms)",
            PrerollGate.releaseWindowBytes, 19_200
        )
        expectEqual(
            "pre-roll byte-to-millisecond conversion is 96 B/ms",
            PrerollGate.pcmBytesPerMillisecond, 96
        )
    }

    // MARK: - Default-off state machine

    private static func defaultOffCases() {
        var state = MonitorSleepState(enabled: false)
        check(
            "disabled: initial mode is awake and not fused",
            state.mode == .awake && !state.fused
        )
        var everSlept = false
        for idle in [0.0, 19.999, 20.0, 86_400.0] as [TimeInterval] {
            if shouldSleep(&state, now: idle, lastAudioAt: 0) {
                everSlept = true
            }
        }
        check(
            "disabled: no idle duration ever triggers sleep",
            !everSlept && state.mode == .awake
        )
        check(
            "disabled: requestWake returns .none",
            state.requestWake(now: 86_401) == .none && state.mode == .awake
        )
        check(
            "disabled: beginSelfCheck returns false",
            !state.beginSelfCheck(now: 86_402) && state.mode == .awake
        )
        state.finishWake(succeeded: false)
        check(
            "disabled: finishWake(false) neither fuses nor leaves awake",
            !state.fused && state.mode == .awake
        )
        state.finishWake(succeeded: true)
        check(
            "disabled: finishWake(true) leaves the state awake and unfused",
            !state.fused && state.mode == .awake
        )
        check(
            "disabled: finishSelfCheck returns false without fusing",
            !state.finishSelfCheck(tapDelivered: false, now: 86_403, lastAudioAt: 0)
                && !state.fused && state.mode == .awake
        )
        check(
            "disabled: wakeTimedOut returns false without changing state",
            !state.wakeTimedOut(now: 86_404)
                && state.mode == .awake && !state.fused
        )
        state.abortSelfCheck()
        check(
            "disabled: abortSelfCheck is a no-op",
            state.mode == .awake && !state.fused
        )
    }

    // MARK: - Idle -> sleep -> wake

    private static func idleAndWakeCases() {
        var boundary = MonitorSleepState(enabled: true)
        check(
            "idle boundary: 19.999 s idle does not sleep",
            !shouldSleep(&boundary, now: 19.999, lastAudioAt: 0)
        )
        check(
            "idle boundary: mode stays awake at 19.999 s",
            boundary.mode == .awake
        )
        check(
            "idle boundary: exactly 20.0 s idle sleeps",
            shouldSleep(&boundary, now: 20.0, lastAudioAt: 0)
        )
        check(
            "idle boundary: the sleep transition lands in .sleeping",
            boundary.mode == .sleeping
        )
        check(
            "sleeping: a sleeping machine never reports a second sleep",
            !shouldSleep(&boundary, now: 1_000.0, lastAudioAt: 0)
                && boundary.mode == .sleeping
        )

        var awake = MonitorSleepState(enabled: true)
        check(
            "wake: requestWake while awake returns .none",
            awake.requestWake(now: 1.0) == .none && awake.mode == .awake
        )

        var waking = MonitorSleepState(enabled: true)
        check(
            "setup: the wake round starts from a sleeping state",
            shouldSleep(&waking, now: 20.0, lastAudioAt: 0)
                && waking.mode == .sleeping
        )
        check(
            "wake: the first request asks to start the monitor",
            waking.requestWake(now: 20.0) == .startMonitor
                && waking.mode == .waking
        )
        check(
            "wake: a repeated request while waking is de-duplicated",
            waking.requestWake(now: 20.1) == .none && waking.mode == .waking
        )
        check(
            "waking: shouldSleep is refused while a wake is in flight",
            !shouldSleep(&waking, now: 100.0, lastAudioAt: 0)
                && waking.mode == .waking
        )
        waking.finishWake(succeeded: true)
        check(
            "wake: a successful finishWake returns awake and stays unfused",
            waking.mode == .awake && !waking.fused
        )
        check(
            "wake: the next idle window is measured from the waking audio time",
            !shouldSleep(&waking, now: 39.999, lastAudioAt: 20.0)
        )
        check(
            "wake: 20 s after the waking audio time it sleeps again",
            shouldSleep(&waking, now: 40.0, lastAudioAt: 20.0)
                && waking.mode == .sleeping
        )
    }

    // MARK: - finishWake outside .waking / mode gates

    private static func finishWakeNoOpCases() {
        var awake = MonitorSleepState(enabled: true)
        awake.finishWake(succeeded: false)
        check(
            "finishWake in .awake: failure does not fuse",
            !awake.fused && awake.mode == .awake
        )
        awake.finishWake(succeeded: true)
        check(
            "finishWake in .awake: success keeps the state awake",
            !awake.fused && awake.mode == .awake
        )

        var sleeping = MonitorSleepState(enabled: true)
        _ = shouldSleep(&sleeping, now: 20.0, lastAudioAt: 0)
        sleeping.finishWake(succeeded: false)
        check(
            "finishWake in .sleeping: failure is a no-op",
            !sleeping.fused && sleeping.mode == .sleeping
        )
        sleeping.finishWake(succeeded: true)
        check(
            "finishWake in .sleeping: success is a no-op",
            !sleeping.fused && sleeping.mode == .sleeping
        )

        var checking = MonitorSleepState(enabled: true)
        _ = shouldSleep(&checking, now: 20.0, lastAudioAt: 0)
        _ = checking.beginSelfCheck(now: 20.5)
        check(
            "setup: a self-check window is open for the finishWake no-op checks",
            checking.mode == .selfChecking
        )
        check(
            "self-checking: shouldSleep is refused during a self-check",
            !shouldSleep(&checking, now: 100.0, lastAudioAt: 0)
                && checking.mode == .selfChecking
        )
        checking.finishWake(succeeded: false)
        check(
            "finishWake in .selfChecking: failure is a no-op",
            !checking.fused && checking.mode == .selfChecking
        )
        checking.finishWake(succeeded: true)
        check(
            "finishWake in .selfChecking: success is a no-op",
            !checking.fused && checking.mode == .selfChecking
        )
    }

    // MARK: - Wake failure and timeout fuse

    private static func fuseCases() {
        var failed = MonitorSleepState(enabled: true)
        _ = shouldSleep(&failed, now: 20.0, lastAudioAt: 0)
        check(
            "setup: the failed-wake state sleeps then requests a wake",
            failed.requestWake(now: 20.1) == .startMonitor
        )
        failed.finishWake(succeeded: false)
        check(
            "wake failure: fused and back to awake",
            failed.fused && failed.mode == .awake
        )
        check(
            "wake failure: a fused session never sleeps again",
            !shouldSleep(&failed, now: 1_000_000.0, lastAudioAt: 0)
        )
        check(
            "wake failure: a fused session produces no wake request",
            failed.requestWake(now: 1_000_001.0) == .none
        )
        check(
            "wake failure: a fused session refuses an idle self-check",
            !failed.beginSelfCheck(now: 1_000_002.0)
        )
        check(
            "wake failure: a fused session ignores a late wake timeout",
            !failed.wakeTimedOut(now: 1_000_003.0)
        )

        var timedOut = MonitorSleepState(enabled: true)
        _ = shouldSleep(&timedOut, now: 30.0, lastAudioAt: 0)
        check(
            "setup: the timeout state sleeps then requests a wake",
            timedOut.requestWake(now: 30.0) == .startMonitor
        )
        check(
            "wake timeout: 1.999 s is before the default 2 s bound",
            !timedOut.wakeTimedOut(now: 31.999)
        )
        check(
            "wake timeout: exactly 2 s reports the timeout",
            timedOut.wakeTimedOut(now: 32.0)
        )
        timedOut.finishWake(succeeded: false)
        check(
            "wake timeout: the production failure path fuses the session",
            timedOut.fused && timedOut.mode == .awake
        )
        check(
            "wake timeout: a late timeout poll after fusing returns false",
            !timedOut.wakeTimedOut(now: 40.0)
        )

        var sleeping = MonitorSleepState(enabled: true)
        _ = shouldSleep(&sleeping, now: 20.0, lastAudioAt: 0)
        check(
            "wake timeout: a poll while sleeping returns false",
            !sleeping.wakeTimedOut(now: 100.0)
        )
    }

    // MARK: - Pending audio blocks sleep

    private static func pendingFramesCases() {
        var onePending = MonitorSleepState(enabled: true)
        check(
            "pending audio: one pending frame blocks sleep",
            !shouldSleep(&onePending, now: 100.0, lastAudioAt: 0, pendingFrames: 1)
                && onePending.mode == .awake
        )
        var manyPending = MonitorSleepState(enabled: true)
        check(
            "pending audio: 4800 pending frames block sleep",
            !shouldSleep(&manyPending, now: 100.0, lastAudioAt: 0, pendingFrames: 4_800)
                && manyPending.mode == .awake
        )
        check(
            "pending audio: zero pending frames allows sleep once drained",
            shouldSleep(&manyPending, now: 100.0, lastAudioAt: 0, pendingFrames: 0)
                && manyPending.mode == .sleeping
        )
        var renderedAhead = MonitorSleepState(enabled: true)
        check(
            "pending audio: negative pending frames (rendered ahead) do not block sleep",
            shouldSleep(&renderedAhead, now: 100.0, lastAudioAt: 0, pendingFrames: -5)
                && renderedAhead.mode == .sleeping
        )
    }

    // MARK: - Pre-roll gate

    private static func prerollGateCases() {
        var unarmed = PrerollGate()
        check(
            "preroll: an unarmed gate passes a chunk",
            unarmed.admit(bytes: 1_920, tapDelivered: false, now: 0) == .pass
        )
        check(
            "preroll: an unarmed gate still passes on a tap callback",
            unarmed.admit(bytes: 1_920, tapDelivered: true, now: 0) == .pass
        )

        var gate = PrerollGate()
        gate.arm(now: 10.0)
        check(
            "preroll: arm records the start instant and clears buffered bytes",
            gate.isArmed && gate.startedAt == 10.0 && gate.bufferedBytes == 0
        )
        check(
            "preroll: the first chunk after arm is held",
            gate.admit(bytes: 1_920, tapDelivered: false, now: 10.0) == .hold
        )
        check(
            "preroll: the held chunk is accounted in bufferedBytes",
            gate.bufferedBytes == 1_920
        )
        check(
            "preroll: a second held chunk adds to bufferedBytes",
            gate.admit(bytes: 960, tapDelivered: false, now: 10.05) == .hold
                && gate.bufferedBytes == 2_880
        )
        check(
            "preroll: a tap callback releases with the tapDelivered cause",
            gate.admit(bytes: 960, tapDelivered: true, now: 10.1)
                == .release(.tapDelivered)
        )

        var timeCap = PrerollGate()
        timeCap.arm(now: 0)
        check(
            "preroll time cap: 299 ms still holds",
            timeCap.admit(bytes: 100, tapDelivered: false, now: 0.299) == .hold
        )
        check(
            "preroll time cap: 300 ms releases with the timeout cause",
            timeCap.admit(bytes: 100, tapDelivered: false, now: 0.3)
                == .release(.timeout)
        )

        var byteCap = PrerollGate()
        byteCap.arm(now: 0)
        check(
            "preroll byte cap: exactly 28 800 B still holds",
            byteCap.admit(bytes: 28_800, tapDelivered: false, now: 0) == .hold
                && byteCap.bufferedBytes == 28_800
        )
        check(
            "preroll byte cap: one more byte releases with the cap cause",
            byteCap.admit(bytes: 1, tapDelivered: false, now: 0)
                == .release(.cap)
        )

        var rearm = PrerollGate()
        rearm.arm(now: 0)
        _ = rearm.admit(bytes: 28_000, tapDelivered: false, now: 0.05)
        rearm.arm(now: 5.0)
        check(
            "preroll: re-arm resets startedAt and bufferedBytes",
            rearm.isArmed && rearm.startedAt == 5.0 && rearm.bufferedBytes == 0
        )
        check(
            "preroll: after re-arm the full byte cap is available again",
            rearm.admit(bytes: 28_800, tapDelivered: false, now: 5.0) == .hold
        )
        rearm.disarm()
        check(
            "preroll: disarm clears the gate state",
            !rearm.isArmed && rearm.startedAt == 0 && rearm.bufferedBytes == 0
        )
        check(
            "preroll: a disarmed gate passes even an oversized chunk",
            rearm.admit(bytes: 1_000_000, tapDelivered: false, now: 5.0) == .pass
        )

        let emptyPlan = PrerollGate.releasePlan(bufferedBytes: [], currentBytes: 0)
        expectEqual(
            "release plan: empty buffers keep nothing",
            emptyPlan.keepCount, 0
        )
        expectEqual(
            "release plan: empty buffers drop nothing",
            emptyPlan.droppedBytes, 0
        )

        let exactWindow = PrerollGate.releasePlan(
            bufferedBytes: [19_200],
            currentBytes: 0
        )
        expectEqual(
            "release plan: a buffered chunk exactly at the window is kept",
            exactWindow.keepCount, 1
        )
        expectEqual(
            "release plan: an exact-window buffered chunk drops nothing",
            exactWindow.droppedBytes, 0
        )

        let oneOver = PrerollGate.releasePlan(
            bufferedBytes: [19_200],
            currentBytes: 1
        )
        expectEqual(
            "release plan: one byte over the window keeps no buffered chunk",
            oneOver.keepCount, 0
        )
        expectEqual(
            "release plan: one byte over the window drops the buffered chunk",
            oneOver.droppedBytes, 19_200
        )

        let oversizedBuffered = PrerollGate.releasePlan(
            bufferedBytes: [19_201],
            currentBytes: 0
        )
        expectEqual(
            "release plan: an oversized buffered chunk is not kept",
            oversizedBuffered.keepCount, 0
        )
        expectEqual(
            "release plan: an oversized buffered chunk is reported as dropped",
            oversizedBuffered.droppedBytes, 19_201
        )

        let oversizedCurrent = PrerollGate.releasePlan(
            bufferedBytes: [100, 200],
            currentBytes: 20_000
        )
        expectEqual(
            "release plan: an oversized current chunk keeps no buffered chunks",
            oversizedCurrent.keepCount, 0
        )
        expectEqual(
            "release plan: an oversized current chunk drops all buffered bytes",
            oversizedCurrent.droppedBytes, 300
        )

        let newestOnly = PrerollGate.releasePlan(
            bufferedBytes: [100, 100, 100],
            currentBytes: 19_100
        )
        expectEqual(
            "release plan: only the newest buffered chunk fits the remaining window",
            newestOnly.keepCount, 1
        )
        expectEqual(
            "release plan: the two older buffered chunks are reported as dropped",
            newestOnly.droppedBytes, 200
        )

        let currentExact = PrerollGate.releasePlan(
            bufferedBytes: [],
            currentBytes: 19_200
        )
        expectEqual(
            "release plan: an exact-window current chunk keeps nothing buffered",
            currentExact.keepCount, 0
        )
        expectEqual(
            "release plan: an exact-window current chunk drops nothing",
            currentExact.droppedBytes, 0
        )

        let currentOver = PrerollGate.releasePlan(
            bufferedBytes: [100],
            currentBytes: 19_201
        )
        expectEqual(
            "release plan: a current chunk over the window is never split",
            currentOver.keepCount, 0
        )
        expectEqual(
            "release plan: a current chunk over the window drops buffered bytes",
            currentOver.droppedBytes, 100
        )

        let multipleFit = PrerollGate.releasePlan(
            bufferedBytes: [4_800, 4_800, 4_800],
            currentBytes: 9_600
        )
        expectEqual(
            "release plan: the newest buffered chunks that fit are kept",
            multipleFit.keepCount, 2
        )
        expectEqual(
            "release plan: the oldest buffered chunk is reported as dropped",
            multipleFit.droppedBytes, 4_800
        )
    }

    // MARK: - Idle self-check gate

    private static func selfCheckGateCases() {
        check(
            "self-check gate: 4.999 s since the last check is refused",
            !shouldRunIdleSelfCheck(
                now: 4.999, lastCheckAt: 0, mode: .sleeping,
                pending: false, healthy: true
            )
        )
        check(
            "self-check gate: exactly 5.0 s since the last check is allowed",
            shouldRunIdleSelfCheck(
                now: 5.0, lastCheckAt: 0, mode: .sleeping,
                pending: false, healthy: true
            )
        )
        check(
            "self-check gate: refused while awake",
            !shouldRunIdleSelfCheck(
                now: 100.0, lastCheckAt: 0, mode: .awake,
                pending: false, healthy: true
            )
        )
        check(
            "self-check gate: refused while waking",
            !shouldRunIdleSelfCheck(
                now: 100.0, lastCheckAt: 0, mode: .waking,
                pending: false, healthy: true
            )
        )
        check(
            "self-check gate: refused while already self-checking",
            !shouldRunIdleSelfCheck(
                now: 100.0, lastCheckAt: 0, mode: .selfChecking,
                pending: false, healthy: true
            )
        )
        check(
            "self-check gate: refused while a rebind is pending",
            !shouldRunIdleSelfCheck(
                now: 100.0, lastCheckAt: 0, mode: .sleeping,
                pending: true, healthy: true
            )
        )
        check(
            "self-check gate: refused when the engine is unhealthy",
            !shouldRunIdleSelfCheck(
                now: 100.0, lastCheckAt: 0, mode: .sleeping,
                pending: false, healthy: false
            )
        )

        var round = MonitorSleepState(enabled: true)
        check(
            "self-check round: the idle state sleeps",
            shouldSleep(&round, now: 20.0, lastAudioAt: 0)
                && round.mode == .sleeping
        )
        check(
            "self-check round: the gate allows a check from sleeping",
            shouldRunIdleSelfCheck(
                now: 20.0, lastCheckAt: 0, mode: round.mode,
                pending: false, healthy: true
            )
        )
        check(
            "self-check round: beginSelfCheck opens the window",
            round.beginSelfCheck(now: 20.0) && round.mode == .selfChecking
        )
        check(
            "self-check round: a delivered tap while still idle returns to sleeping",
            round.finishSelfCheck(tapDelivered: true, now: 21.0, lastAudioAt: 0)
                && round.mode == .sleeping
        )
        check(
            "self-check round: an event 1 s later is still rate limited",
            !shouldRunIdleSelfCheck(
                now: 21.0, lastCheckAt: 20.0, mode: round.mode,
                pending: false, healthy: true
            )
        )
        check(
            "self-check round: exactly 5 s after the check may open again",
            shouldRunIdleSelfCheck(
                now: 25.0, lastCheckAt: 20.0, mode: round.mode,
                pending: false, healthy: true
            )
        )

        var interrupted = MonitorSleepState(enabled: true)
        _ = shouldSleep(&interrupted, now: 20.0, lastAudioAt: 0)
        _ = interrupted.beginSelfCheck(now: 20.5)
        check(
            "self-check interrupt: real audio returns .leaveSelfCheck",
            interrupted.requestWake(now: 21.0) == .leaveSelfCheck
                && interrupted.mode == .awake
        )
        check(
            "self-check interrupt: a second request returns .none",
            interrupted.requestWake(now: 21.1) == .none
        )
        check(
            "self-check interrupt: a late completion reports no new sleep round",
            !interrupted.finishSelfCheck(
                tapDelivered: true, now: 21.2, lastAudioAt: 21.0
            )
        )

        var failedCheck = MonitorSleepState(enabled: true)
        _ = shouldSleep(&failedCheck, now: 20.0, lastAudioAt: 0)
        _ = failedCheck.beginSelfCheck(now: 20.5)
        check(
            "self-check failure: a window without a tap callback fuses the session",
            !failedCheck.finishSelfCheck(
                tapDelivered: false, now: 21.5, lastAudioAt: 0
            )
                && failedCheck.fused && failedCheck.mode == .awake
        )
    }

    // MARK: - Monitor configuration change gate

    private static func configChangeGateCases() {
        check(
            "config gate: 0.999 s after arming is refused",
            !shouldAcceptMonitorConfigChange(
                now: 10.999, lastArmedAt: 10.0, engineHealthy: true,
                mode: .awake, pending: false
            )
        )
        check(
            "config gate: exactly 1.0 s after arming is accepted",
            shouldAcceptMonitorConfigChange(
                now: 11.0, lastArmedAt: 10.0, engineHealthy: true,
                mode: .awake, pending: false
            )
        )
        check(
            "config gate: refused while sleeping",
            !shouldAcceptMonitorConfigChange(
                now: 100.0, lastArmedAt: 0, engineHealthy: true,
                mode: .sleeping, pending: false
            )
        )
        check(
            "config gate: refused while waking",
            !shouldAcceptMonitorConfigChange(
                now: 100.0, lastArmedAt: 0, engineHealthy: true,
                mode: .waking, pending: false
            )
        )
        check(
            "config gate: refused while self-checking",
            !shouldAcceptMonitorConfigChange(
                now: 100.0, lastArmedAt: 0, engineHealthy: true,
                mode: .selfChecking, pending: false
            )
        )
        check(
            "config gate: refused while a rebind is pending",
            !shouldAcceptMonitorConfigChange(
                now: 100.0, lastArmedAt: 0, engineHealthy: true,
                mode: .awake, pending: true
            )
        )
        check(
            "config gate: refused when the engine is unhealthy",
            !shouldAcceptMonitorConfigChange(
                now: 100.0, lastArmedAt: 0, engineHealthy: false,
                mode: .awake, pending: false
            )
        )
    }

    // MARK: - Entry point

    private static func main() {
        constantsCases()
        defaultOffCases()
        idleAndWakeCases()
        finishWakeNoOpCases()
        fuseCases()
        pendingFramesCases()
        prerollGateCases()
        selfCheckGateCases()
        configChangeGateCases()
        if harnessFailures == 0 && harnessChecks > 0 {
            print("IDLE-SLEEP HARNESS PASS")
            exit(0)
        }
        print("IDLE-SLEEP HARNESS FAILURES: \(harnessFailures) of \(harnessChecks)")
        exit(1)
    }
}
