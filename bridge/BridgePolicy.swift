import Foundation
import AVFoundation

// ---------------------------------------------------------------------------
// Pure decision logic. Everything in this section is independent of CoreAudio
// and is exercised by `--self-test`, so it can be verified on a machine with
// no audio device and without touching the real engine.
// ---------------------------------------------------------------------------

/// Retry policy for failed engine restarts. The helper used to retry on every
/// incoming chunk (50/s) with no backoff, which produced a log storm and kept
/// the readback watchdog from ever judging the engine silent. The app only
/// respawns a helper that exits, so it must eventually exit instead of looping
/// forever.
struct RestartPolicy {
    static let retryDelays: [TimeInterval] = [0.5, 1.0, 2.0, 2.0, 2.0]
    static let maxFailures = 5

    private(set) var consecutiveFailures = 0
    private(set) var nextAttemptAt: Date?

    func canAttempt(now: Date, shuttingDown: Bool) -> Bool {
        if shuttingDown { return false }
        if let nextAttemptAt, now < nextAttemptAt { return false }
        return true
    }

    /// Returns true when the helper must exit instead of retrying.
    mutating func recordFailure(now: Date) -> Bool {
        consecutiveFailures += 1
        if consecutiveFailures >= Self.maxFailures {
            nextAttemptAt = nil
            return true
        }
        let index = min(consecutiveFailures - 1, Self.retryDelays.count - 1)
        nextAttemptAt = now.addingTimeInterval(Self.retryDelays[index])
        return false
    }

    mutating func resetAfterSuccess() {
        consecutiveFailures = 0
        nextAttemptAt = nil
    }
}

enum QueueAction: Equatable {
    case none
    case drop
    case restart
}

struct QueueVerdict: Equatable {
    let action: QueueAction
    /// True when the verify timer scheduled by a previous drop expired on this
    /// evaluation, whether it passed or failed.
    let verified: Bool
}

/// Closed-loop queue decisions, separated from the CoreAudio side effects so
/// `--self-test` can prove the ordering: a pending post-drop verify is always
/// evaluated before another drop is allowed to reset its timer (the old code
/// reset `verifyQueueAt` unconditionally, so a continuously over-full queue
/// never reached the "still full after drop -> restart" branch).
struct QueueDecision {
    static let queueJumpMs: Double = 320
    static let verifyThresholdMs: Double = 256
    static let targetMs: Double = 120
    static let verifyDelay: TimeInterval = 2.0
    static let dropWindow: TimeInterval = 30.0
    static let lowClear: TimeInterval = 60.0
    static let lowThresholdMs: Double = 200

    private(set) var highQueueChecks = 0
    private(set) var verifyAt: Date?
    private(set) var lastDropAt: Date?
    private(set) var dropsSinceRestart = 0
    private(set) var lowSince: Date?

    /// A second drop within the window means the cheap "jump to live edge"
    /// recovery is not working and the engine must be rebuilt.
    static func escalatesDrop(
        now: Date,
        lastDropAt: Date?,
        dropsSinceRestart: Int
    ) -> Bool {
        guard dropsSinceRestart > 0, let lastDropAt else { return false }
        return now.timeIntervalSince(lastDropAt) <= dropWindow
    }

    /// Continuous healthy depth for a minute proves recovery; forget earlier
    /// drops so two unrelated incidents do not escalate into a restart.
    static func clearsDropHistory(now: Date, lowSince: Date?) -> Bool {
        guard let lowSince else { return false }
        return now.timeIntervalSince(lowSince) >= lowClear
    }

    mutating func evaluate(
        now: Date,
        queueMs: Double,
        dropStillOutstanding: Bool
    ) -> QueueVerdict {
        if queueMs > Self.queueJumpMs {
            highQueueChecks += 1
        } else {
            highQueueChecks = 0
        }

        if queueMs < Self.lowThresholdMs {
            if lowSince == nil { lowSince = now }
        } else {
            lowSince = nil
        }

        // Long stretches at a healthy depth mean the controller recovered;
        // do not let two unrelated drops hours apart escalate to a restart.
        if Self.clearsDropHistory(now: now, lowSince: lowSince) {
            dropsSinceRestart = 0
            lastDropAt = nil
        }

        var verified = false
        // Verify must come first: if the queue is still stale two seconds
        // after a drop, escalate even when the high-check counter would also
        // trigger another drop on this tick.
        if let verifyAt, now >= verifyAt {
            self.verifyAt = nil
            verified = true
            if queueMs > Self.verifyThresholdMs || dropStillOutstanding {
                return QueueVerdict(action: .restart, verified: true)
            }
        }

        if highQueueChecks >= 2 {
            highQueueChecks = 0
            if Self.escalatesDrop(
                now: now,
                lastDropAt: lastDropAt,
                dropsSinceRestart: dropsSinceRestart
            ) {
                // A second drop shortly after the first means stop()/play()
                // is not fixing the backlog; rebuild the engine instead.
                dropsSinceRestart += 1
                self.lastDropAt = now
                return QueueVerdict(action: .restart, verified: verified)
            }
            dropsSinceRestart = 1
            lastDropAt = now
            verifyAt = now.addingTimeInterval(Self.verifyDelay)
            return QueueVerdict(action: .drop, verified: verified)
        }

        return QueueVerdict(action: .none, verified: verified)
    }

    mutating func noteRestartSuccess() {
        highQueueChecks = 0
        verifyAt = nil
        lastDropAt = nil
        dropsSinceRestart = 0
        lowSince = nil
    }
}

/// Closed-loop render accounting for the output player queue.
///
/// The player timeline keeps advancing while it plays with nothing scheduled
/// (an idle stream, a pause, the gap before a burst). Only frames that were
/// already scheduled can have rendered, so every timeline observation settles
/// against the scheduled total that existed then; excess timeline advance is
/// unscheduled silence and must be discarded, never banked as credit for a
/// buffer scheduled later.
struct RenderQueueAccounting {
    private(set) var scheduledTotal: Int64 = 0
    private(set) var renderedTotal: Int64 = 0
    private(set) var lastPlayerSampleTime: Int64 = 0

    var pendingFrames: Int64 {
        let pending = scheduledTotal - renderedTotal
        return pending > 0 ? pending : 0
    }

    mutating func reset() {
        scheduledTotal = 0
        renderedTotal = 0
        lastPlayerSampleTime = 0
    }

    /// Fold one player-timeline observation into `renderedTotal`. Only frames
    /// already scheduled at this observation can have rendered; any excess
    /// timeline advance is unscheduled silence and is discarded, not banked.
    mutating func observe(sampleTime: Int64) {
        guard sampleTime >= lastPlayerSampleTime else {
            // The player timeline restarted behind our back. Re-anchor instead
            // of freezing; the explicit stop paths already reset the totals.
            lastPlayerSampleTime = sampleTime
            return
        }
        let delta = sampleTime - lastPlayerSampleTime
        let remaining = scheduledTotal - renderedTotal
        if remaining > 0 {
            renderedTotal += min(delta, remaining)
        }
        lastPlayerSampleTime = sampleTime
    }

    /// Settle the pre-schedule timeline against the OLD total, then add the
    /// buffer's frames. Without settling first, an idle gap since the last
    /// tick is clamped against the new total and hides the fresh backlog.
    mutating func schedule(frames: Int64, sampleTime: Int64?) {
        if let sampleTime {
            observe(sampleTime: sampleTime)
        }
        if frames > 0 {
            scheduledTotal += frames
        }
    }
}

/// Tracks scheduled buffers per player generation. A drop starts a new
/// generation; the old generation's outstanding buffers are what the verify
/// step checks. `player.stop()` is documented to invoke the `.dataPlayedBack`
/// completion for unfinished buffers, so a count that stays non-zero at verify
/// means the stop did not actually release them and the engine must restart.
struct BufferGenerationTracker {
    private(set) var currentGeneration: UInt64 = 0
    private(set) var outstanding: [UInt64: Int] = [:]
    private(set) var droppedGeneration: UInt64?

    var outstandingCount: Int {
        outstanding.values.reduce(0, +)
    }

    mutating func schedule() -> UInt64 {
        let generation = currentGeneration
        outstanding[generation, default: 0] += 1
        return generation
    }

    mutating func complete(_ generation: UInt64) {
        guard let count = outstanding[generation] else { return }
        if count <= 1 {
            outstanding.removeValue(forKey: generation)
        } else {
            outstanding[generation] = count - 1
        }
    }

    @discardableResult
    mutating func drop() -> UInt64 {
        let generation = currentGeneration
        droppedGeneration = generation
        currentGeneration &+= 1
        return generation
    }

    func hasOutstandingDropped() -> Bool {
        guard let droppedGeneration else { return false }
        return (outstanding[droppedGeneration] ?? 0) > 0
    }

    mutating func clearDroppedMarker() {
        droppedGeneration = nil
    }

    mutating func restartSucceeded() {
        currentGeneration &+= 1
        outstanding.removeAll()
        droppedGeneration = nil
    }
}

enum NoHearPermission: Equatable {
    case authorized
    case denied
    case restricted
    case notDetermined
}

enum NoHearArming: Equatable {
    case allowed
    case permissionDenied
    case permissionUndetermined
    case monitorNotBound
    case waitingForTap
}

/// The readback watchdog may only judge "the device is silent" when the
/// monitor tap is actually delivering samples from the same device. Under the
/// app sandbox a tap without microphone entitlement stays installed but silent;
/// treating that as device silence restarts the engine every 2 s.
func canArmNoHear(
    permission: NoHearPermission,
    monitorBound: Bool,
    everDelivered: Bool
) -> NoHearArming {
    switch permission {
    case .denied, .restricted:
        return .permissionDenied
    case .notDetermined:
        return .permissionUndetermined
    case .authorized:
        guard monitorBound else { return .monitorNotBound }
        guard everDelivered else { return .waitingForTap }
        return .allowed
    }
}

/// Duration of continuous loud output that counts as "the device should be
/// playing this right now". A pause longer than this starts a new loud run.
let noHearLoudWindowSeconds: TimeInterval = 0.7
/// Grace after a loud run starts before a missing readback is treated as a
/// fault. The monitor tap buffers 4096 frames (~85 ms at 48 kHz), so audio
/// that started less than one tap buffer ago cannot have been heard yet.
let noHearGraceSeconds: TimeInterval = 1.5
/// Genuine audible readback within this window resets `noHearRestarts`.
/// Post-restart grace must not feed this check, or a wedged monitor engine can
/// never reach `noHearRestarts >= 2` to trigger `rebindMonitor()`.
let noHearRecentReadbackSeconds: TimeInterval = 0.5

/// True only when the monitor tap itself recently observed audible signal.
func noHearShouldResetRestarts(now: Date, lastRealHeardAt: Date) -> Bool {
    now.timeIntervalSince(lastRealHeardAt) < noHearRecentReadbackSeconds
}

/// Effective silence anchor combining genuine tap readback and non-audible
/// post-restart / monitor-arm grace.
func noHearEffectiveHeardAt(
    lastRealHeardAt: Date,
    lastRestartGraceAt: Date
) -> Date {
    max(lastRealHeardAt, lastRestartGraceAt)
}

/// Verdict for one parent-watchdog tick.
enum ParentWatchdogVerdict: Equatable {
    case alive
    case exit
    case warnEperm
}

/// Evaluates whether the monitored parent process is still alive.
///
/// Inside App Sandbox, `kill(parentPid, 0)` can return `EPERM` even for our
/// own parent. When `initialPpid == parentPid`, `getppid()` remains permitted
/// and changes (typically to 1 / launchd) as soon as the parent exits; when
/// `initialPpid != parentPid`, `kill(parentPid, 0)` is the only check.
func evaluateParentWatchdog(
    parentPid: pid_t,
    initialPpid: pid_t,
    currentPpid: pid_t,
    killResult: Int32,
    killErrno: Int32
) -> ParentWatchdogVerdict {
    if initialPpid == parentPid && currentPpid != parentPid {
        return .exit
    }
    if killResult == 0 {
        return .alive
    }
    switch killErrno {
    case EPERM:
        return initialPpid == parentPid ? .alive : .warnEperm
    case ESRCH:
        return .exit
    default:
        return .alive
    }
}

/// True when loud audio has been scheduled recently but the readback monitor
/// has not heard anything for longer than the grace window.
///
/// `loudRunStartAt` anchors the current contiguous loud run. After a pause the
/// grace must be counted from the first loud chunk, not from the last audible
/// moment: at startup the monitor is armed seconds before any tone exists, so
/// judging the tone against the arm time restarted a healthy engine ~100 ms
/// after the tone began (watchdog false positive at the silence -> speech
/// transition). A run that stays loud without readback still fires once the
/// grace has elapsed, so this does not weaken detection of a dead device.
func noHearShouldFire(
    now: Date,
    lastHeardAt: Date,
    lastLoudOutAt: Date,
    loudRunStartAt: Date
) -> Bool {
    let loudAgo = now.timeIntervalSince(lastLoudOutAt)
    let silentAnchor = max(lastHeardAt, loudRunStartAt)
    let silentAgo = now.timeIntervalSince(silentAnchor)
    return loudAgo < noHearLoudWindowSeconds && silentAgo > noHearGraceSeconds
}

/// Bounded window in which missed short utterances accumulate before the
/// watchdog recovers the engine.
let noHearPulseWindowSeconds: TimeInterval = 30.0
/// Number of missed short utterances inside the window that triggers recovery.
let noHearPulseThreshold: Int = 6

/// Accumulates loud runs that should have been read back but were not.
///
/// The continuous no-hear predicate only sees a long loud run followed by
/// silence. Intermittent short utterances separated by pauses longer than
/// `noHearLoudWindowSeconds` never keep it alive, yet every one of them is
/// audio the device failed to deliver. A run is captured once while pending,
/// finalized when a newer run starts or the loud window elapses, and counted
/// as missed only when no genuine readback at or after its start has been
/// heard. A real readback clears the accumulation at once. Firing clears only
/// the missed starts, so the finalized marker keeps the run that triggered it
/// from being counted again.
struct NoHearPulseTracker: Equatable {
    private(set) var missedPulseStarts: [Date] = []
    private(set) var pendingRunStart: Date?
    private(set) var lastFinalizedRunStart: Date?
    var missedCount: Int { missedPulseStarts.count }

    /// Drops every stored field back to its initial state.
    mutating func reset() {
        missedPulseStarts = []
        pendingRunStart = nil
        lastFinalizedRunStart = nil
    }

    /// Feeds one watchdog tick. Returns true when enough missed pulses
    /// accumulated inside the window to request recovery.
    mutating func observe(
        now: Date,
        loudRunStartAt: Date,
        lastLoudOutAt: Date,
        lastRealHeardAt: Date
    ) -> Bool {
        // A pulse start is always a real Date. Distant-past run markers mean
        // the stream has not produced a loud chunk since the last reset, so a
        // pending run must neither be captured nor counted as missed.
        if loudRunStartAt == Date.distantPast || lastLoudOutAt == Date.distantPast {
            pendingRunStart = nil
            return false
        }
        if let pending = pendingRunStart,
           loudRunStartAt != pending
               || now.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
            pendingRunStart = nil
            lastFinalizedRunStart = pending
            if lastRealHeardAt < pending {
                missedPulseStarts.append(pending)
            }
        }
        var starts = missedPulseStarts
        if let pending = pendingRunStart {
            starts.append(pending)
        }
        if let oldest = starts.min(), lastRealHeardAt >= oldest {
            missedPulseStarts.removeAll()
            return false
        }
        if pendingRunStart == nil && loudRunStartAt != lastFinalizedRunStart {
            pendingRunStart = loudRunStartAt
        }
        missedPulseStarts.removeAll {
            now.timeIntervalSince($0) > noHearPulseWindowSeconds
        }
        if missedPulseStarts.count >= noHearPulseThreshold {
            missedPulseStarts.removeAll()
            return true
        }
        return false
    }
}

/// True when a readback-monitor input format can be handed to `installTap`.
///
/// A device that is mid-reload, gone or being reconfigured reports a zero (and
/// on some HAL paths a NaN or infinite) sample rate and/or a zero channel
/// count. `installTap` raises an Objective-C exception for such a format, which
/// Swift cannot catch and which terminates the helper, so the monitor refuses
/// the format, logs why and retries on the next watchdog tick instead.
func isValidMonitorFormat(sampleRate: Double, channelCount: Int) -> Bool {
    guard sampleRate.isFinite, sampleRate > 0, channelCount > 0 else {
        return false
    }
    return true
}

// ---------------------------------------------------------------------------
// Readback-monitor idle sleep (opt-in). Off by default: the monitor keeps
// running exactly as it always has, and only an explicit command-line flag
// enables the sleep state machine below. Everything on this path is timed with
// `ProcessInfo.processInfo.systemUptime` (monotonic); `Date()` stays on the
// pre-existing no-hear ladder only.
// ---------------------------------------------------------------------------

/// Idle time with no incoming PCM block before the monitor is stopped. Ten
/// times the 2 s long-pause reset, and longer than the 10 s permission retry
/// and the 10 s queue-log silence window.
let monitorIdleSleepSeconds: TimeInterval = 20
/// The pre-roll gate holds the chunks that opened a wake until the new tap has
/// delivered once, but never longer than this (300 ms, or 28 800 B = 300 ms at
/// 48 kHz mono PCM16, whichever comes first). These caps decide *when* the
/// buffer is released; how much of it may still reach the player is the
/// release window on `PrerollGate`.
let monitorPrerollCapSeconds: TimeInterval = 0.3
let monitorPrerollCapBytes = 28_800
let monitorPrerollPollSeconds: TimeInterval = 0.02
/// One bounded self-check after an idle hardware/configuration event, polled
/// every 50 ms and rate limited to one per 5 s.
let monitorSelfCheckSeconds: TimeInterval = 1.0
let monitorSelfCheckPollSeconds: TimeInterval = 0.05
let monitorSelfCheckInterval: TimeInterval = 5.0
/// A wake that has not completed within this window is a failure and fuses
/// the sleep feature for the rest of the process.
let monitorWakeTimeoutSeconds: TimeInterval = 2.0
/// Monitor configuration notifications are merged into one delayed rebind and
/// rate limited by this cooldown.
let monitorConfigRebindDelay: TimeInterval = 0.5
let monitorConfigRebindCooldown: TimeInterval = 1.0
/// Idle queue log lines that would print `queue=0ms` are silenced only after
/// this much time without audio; the 5 s cadence itself is unchanged.
let idleQueueLogSilenceSeconds: TimeInterval = 10.0
/// The profile file is watched through its directory; the fallback poll only
/// covers lost events, and a missing directory is retried sooner.
let profileFallbackPollSeconds: TimeInterval = 15.0
let profileMissingDirectoryRetrySeconds: TimeInterval = 2.0
let profileEventDebounceSeconds: TimeInterval = 0.05

/// Idle-sleep state machine for the readback monitor.
///
/// With the flag off every transition is a no-op, so the default path keeps
/// the monitor running and logs exactly what it logged before. `shouldSleep`
/// performs the `.awake -> .sleeping` transition itself, so the verdict and
/// the state change share one critical section and a chunk arriving at the
/// same instant cannot be scheduled into a monitor that just stopped.
struct MonitorSleepState {
    enum Mode: Equatable {
        case awake
        case sleeping
        case waking
        case selfChecking
    }

    enum WakeRequest: Equatable {
        case none
        case startMonitor
        case leaveSelfCheck
    }

    let enabled: Bool
    let idleSeconds: TimeInterval
    private(set) var mode: Mode = .awake
    /// Set when a wake failed (or timed out); the monitor then stays running
    /// for the rest of this process instead of trying to sleep again.
    private(set) var fused = false
    private var wakeStartedAt: TimeInterval = 0
    private var selfCheckStartedAt: TimeInterval = 0

    init(enabled: Bool, idleSeconds: TimeInterval = monitorIdleSleepSeconds) {
        self.enabled = enabled
        self.idleSeconds = idleSeconds
    }

    /// Every entry condition in one place: the feature is
    /// on, the session is not fused, the monitor is awake, this arm has
    /// delivered a tap callback, the output engine runs, an input source is
    /// installed, the playback queue is drained and the stream has been idle
    /// long enough.
    mutating func shouldSleep(
        now: TimeInterval,
        lastAudioAt: TimeInterval,
        monitorHealthy: Bool,
        outputEngineRunning: Bool,
        pendingFrames: Int64,
        inputConnected: Bool
    ) -> Bool {
        guard enabled, !fused, mode == .awake, monitorHealthy,
              outputEngineRunning, inputConnected, pendingFrames <= 0,
              now - lastAudioAt >= idleSeconds else {
            return false
        }
        mode = .sleeping
        return true
    }

    mutating func requestWake(now: TimeInterval) -> WakeRequest {
        guard enabled, !fused else { return .none }
        switch mode {
        case .awake:
            return .none
        case .sleeping:
            mode = .waking
            wakeStartedAt = now
            return .startMonitor
        case .waking:
            // Another chunk already asked for the same wake.
            return .none
        case .selfChecking:
            // The monitor is running during a self-check, so real audio only
            // has to end the window; no second start is needed.
            mode = .awake
            return .leaveSelfCheck
        }
    }

    mutating func finishWake(succeeded: Bool) {
        guard mode == .waking else { return }
        if succeeded {
            mode = .awake
        } else {
            fused = true
            mode = .awake
        }
    }

    mutating func wakeTimedOut(
        now: TimeInterval,
        timeout: TimeInterval = monitorWakeTimeoutSeconds
    ) -> Bool {
        guard mode == .waking else { return false }
        return now - wakeStartedAt >= timeout
    }

    mutating func beginSelfCheck(now: TimeInterval) -> Bool {
        guard enabled, !fused, mode == .sleeping else { return false }
        mode = .selfChecking
        selfCheckStartedAt = now
        return true
    }

    /// Ends one self-check window. Returns true when the monitor may go back
    /// to sleep (the new tap delivered and the stream is still idle); a window
    /// without a delivery fuses the session, and the regular watchdog paths
    /// (`monitor tap has not delivered` / `monitor start failed`) take over.
    mutating func finishSelfCheck(
        tapDelivered: Bool,
        now: TimeInterval,
        lastAudioAt: TimeInterval
    ) -> Bool {
        guard mode == .selfChecking else { return false }
        if tapDelivered && !fused && now - lastAudioAt >= idleSeconds {
            mode = .sleeping
            return true
        }
        if !tapDelivered {
            fused = true
        }
        mode = .awake
        return false
    }

    /// Abandons a self-check window because the environment changed while it
    /// was open (an engine restart began, the helper is shutting down, or the
    /// output engine stopped). The window proved nothing about the readback,
    /// so this is not a delivery verdict: the state machine returns to
    /// `.awake` without fusing, which leaves a later idle round able to sleep.
    mutating func abortSelfCheck() {
        guard mode == .selfChecking else { return }
        mode = .awake
    }
}

/// Buffers the first chunks of a sleep -> wake transition until the freshly
/// installed monitor tap has delivered once, so the opening of a phrase is not
/// lost while the monitor arms. Bounded in time and bytes: a limit decides when
/// the buffer is released, and `releasePlan(bufferedBytes:currentBytes:)`
/// decides how much of it is still handed over.
struct PrerollGate {
    enum Release: Equatable {
        case tapDelivered
        case timeout
        case cap
    }

    enum Decision: Equatable {
        case pass
        case hold
        case release(Release)
    }

    /// At release only the newest audio inside this window is handed to the
    /// scheduler; older buffered audio is dropped with one summary line. A
    /// burst at or below 200 ms stays under the closed-loop controller's
    /// 320 ms drop threshold, so waking up cannot hand the player a backlog
    /// the controller would rather discard than drain at its drift step.
    static let releaseWindowBytes = 19_200
    /// 48 kHz mono PCM16 is 96 000 B/s, i.e. 96 B per millisecond; the
    /// dropped-ms summary line is derived from it.
    static let pcmBytesPerMillisecond = 96

    private(set) var isArmed = false
    private(set) var startedAt: TimeInterval = 0
    private(set) var bufferedBytes = 0

    /// Records the arming instant (the wake request, not the first chunk).
    mutating func arm(now: TimeInterval) {
        isArmed = true
        startedAt = now
        bufferedBytes = 0
    }

    mutating func admit(
        bytes: Int,
        tapDelivered: Bool,
        now: TimeInterval
    ) -> Decision {
        guard isArmed else { return .pass }
        if tapDelivered { return .release(.tapDelivered) }
        if now - startedAt >= monitorPrerollCapSeconds {
            return .release(.timeout)
        }
        if bufferedBytes + bytes > monitorPrerollCapBytes {
            return .release(.cap)
        }
        bufferedBytes += bytes
        return .hold
    }

    mutating func disarm() {
        isArmed = false
        startedAt = 0
        bufferedBytes = 0
    }

    /// Picks what a release may still hand to `schedule`: the newest buffered
    /// chunks that fit the release window together with the chunk that tripped
    /// the release (or the one that was live when a poll released the gate).
    /// The live chunk is never split or dropped, so the released burst stays
    /// inside the window unless one chunk alone is larger. Returns how many
    /// leading (oldest) buffered chunks are dropped and how many bytes they
    /// carried.
    static func releasePlan(
        bufferedBytes: [Int],
        currentBytes: Int
    ) -> (keepCount: Int, droppedBytes: Int) {
        var total = currentBytes
        var keepCount = 0
        for bytes in bufferedBytes.reversed() {
            if total + bytes > releaseWindowBytes { break }
            total += bytes
            keepCount += 1
        }
        let dropped = bufferedBytes.prefix(bufferedBytes.count - keepCount)
        return (keepCount, dropped.reduce(0, +))
    }
}

/// True when a monitor configuration notification may schedule a rebind: not
/// already pending, the engine is healthy, the session is awake and the last
/// arm is older than the cooldown.
func shouldAcceptMonitorConfigChange(
    now: TimeInterval,
    lastArmedAt: TimeInterval,
    engineHealthy: Bool,
    mode: MonitorSleepState.Mode,
    pending: Bool,
    cooldown: TimeInterval = monitorConfigRebindCooldown
) -> Bool {
    !pending && engineHealthy && mode == .awake && now - lastArmedAt >= cooldown
}

/// True when an idle hardware/configuration event may start one self-check
/// window: asleep, not already checking, engine healthy and outside the
/// rate-limit interval.
func shouldRunIdleSelfCheck(
    now: TimeInterval,
    lastCheckAt: TimeInterval,
    mode: MonitorSleepState.Mode,
    pending: Bool,
    healthy: Bool,
    interval: TimeInterval = monitorSelfCheckInterval
) -> Bool {
    !pending && healthy && mode == .sleeping && now - lastCheckAt >= interval
}

/// The queue log line is suppressed only when it would print `queue=0ms` on a
/// stream that has been idle past the silence window; while audio flows, the
/// 5 s cadence is unchanged.
func shouldLogQueueLine(
    idleSeconds: TimeInterval,
    queueMs: Double,
    silenceAfter: TimeInterval = idleQueueLogSilenceSeconds
) -> Bool {
    if idleSeconds <= silenceAfter { return true }
    return Int(queueMs) != 0
}

/// Returns the new profile when the file's value differs from the applied one.
func profileChangeCandidate(
    lastApplied: AudioProfile,
    fileProfile: AudioProfile
) -> AudioProfile? {
    fileProfile == lastApplied ? nil : fileProfile
}

/// Frame capacity for a pooled player buffer: at least 1024 frames and a power
/// of two, so a small chunk cannot force a fresh allocation every time.
func bufferPoolCapacityFrames(_ frames: Int) -> AVAudioFrameCount {
    var capacity = 1024
    while capacity < frames {
        capacity <<= 1
    }
    return AVAudioFrameCount(capacity)
}

/// Bounded free list of reusable player buffers. `give` never grows past the
/// limit and `take` never blocks: the audio path falls back to a fresh
/// allocation instead of stalling.
struct ReusablePool<Element: AnyObject> {
    let limit: Int
    private var free: [Element] = []

    init(limit: Int) {
        self.limit = max(1, limit)
        free.reserveCapacity(self.limit)
    }

    mutating func take(where predicate: (Element) -> Bool) -> Element? {
        guard let index = free.firstIndex(where: predicate) else { return nil }
        return free.remove(at: index)
    }

    mutating func give(_ element: Element) {
        if free.count < limit {
            free.append(element)
        }
    }
}

/// Byte-stable facade in front of `AudioProcessor`.
///
/// The `.off` (passthrough) profile returns the input `Data` untouched, so the
/// hot path performs no copy and no DSP work. The facade still tracks the
/// processor's odd-byte carry in every mode: when a byte is parked, the next
/// chunk's output belongs to a different alignment and must go through the
/// processor. Any `setProfile` call also forces the next chunk through the
/// processor so it can run the `.off` boundary reset or apply the new profile.
final class BridgeDsp {
    private let processor: AudioProcessor
    private let lock = NSLock()
    private var pendingProfile: AudioProfile?
    private var current: AudioProfile
    private var carry = false
    private var needsReset = false

    init(profile: AudioProfile, sampleRate: Float = 48000) {
        processor = AudioProcessor(profile: profile, sampleRate: sampleRate)
        current = profile
    }

    /// Records the request only; `process` applies it inside its own critical
    /// section so a profile switch and the next chunk cannot interleave.
    func setProfile(_ profile: AudioProfile) {
        lock.lock()
        pendingProfile = profile
        lock.unlock()
    }

    func process(_ input: Data) -> Data {
        lock.lock()
        let hadPendingProfile = pendingProfile != nil
        if let next = pendingProfile {
            pendingProfile = nil
            // Crossing the bypass boundary in either direction invalidates the
            // processor state (AudioProcessor.apply mirrors this), so the next
            // chunk must take the slow path even when it is aligned.
            if (current == .off) != (next == .off) {
                needsReset = true
            }
            current = next
            processor.setProfile(next)
        }
        let bypass = current == .off
        if bypass, !needsReset, !carry, !hadPendingProfile, input.count % 2 == 0 {
            lock.unlock()
            return input
        }
        if needsReset {
            processor.reset()
            needsReset = false
            carry = false
        }
        let output = processor.process(input)
        // Every chunk that reaches the processor updates the carry, including
        // odd chunks while bypassed.
        carry = ((carry ? 1 : 0) + input.count) % 2 == 1
        lock.unlock()
        return output
    }

    func reset() {
        lock.lock()
        carry = false
        needsReset = false
        processor.reset()
        lock.unlock()
    }
}

/// Watches the directory that holds the profile file.
///
/// The app writes the file with a same-directory temporary file plus rename,
/// so the inode opened at startup is replaced on every switch and a watcher on
/// the file itself would go deaf after the first change. A 15 s fallback poll
/// covers lost events, and a missing directory (the app may create it after
/// the helper started) is retried every 2 s, which also reinstalls the watch.
final class ProfileFileWatcher {
    private let path: String
    private let directory: String
    private let onProfile: (AudioProfile) -> Void
    private let watchQueue = DispatchQueue(label: "pcm2blackhole.profile")
    private var source: DispatchSourceFileSystemObject?
    private var fallbackTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var lastApplied: AudioProfile

    init(path: String, initial: AudioProfile, onProfile: @escaping (AudioProfile) -> Void) {
        self.path = path
        self.directory = (path as NSString).deletingLastPathComponent
        self.lastApplied = initial
        self.onProfile = onProfile
    }

    /// Everything below runs on `watchQueue`, so the source, the timers and the
    /// applied profile need no further locking.
    func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.installSource()
            self.reload()
            self.startFallbackTimer()
            self.startRetryTimer()
        }
    }

    /// Open the profile directory and watch it for write/rename/delete. A
    /// delete or revoke tears the watch down and rebuilds it, because the
    /// directory (or the watch itself) was replaced.
    private func installSource() {
        source?.cancel()
        source = nil
        let fd = open(directory, O_EVTONLY)
        guard fd >= 0 else { return }
        let next = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke],
            queue: watchQueue
        )
        next.setEventHandler { [weak self] in
            guard let self else { return }
            if next.data.contains(.delete) || next.data.contains(.revoke) {
                self.installSource()
                self.reload()
                return
            }
            self.watchQueue.asyncAfter(
                deadline: .now() + profileEventDebounceSeconds
            ) { [weak self] in
                self?.reload()
            }
        }
        next.setCancelHandler {
            close(fd)
        }
        source = next
        next.resume()
    }

    /// Lost events are covered by one poll per `profileFallbackPollSeconds`.
    private func startFallbackTimer() {
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(
            deadline: .now() + profileFallbackPollSeconds,
            repeating: profileFallbackPollSeconds,
            leeway: .seconds(1)
        )
        timer.setEventHandler { [weak self] in
            self?.reload()
        }
        timer.resume()
        fallbackTimer = timer
    }

    /// While the directory does not exist there is no event source to lose:
    /// reinstall it (and read once) on the shorter retry cadence.
    private func startRetryTimer() {
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(
            deadline: .now() + profileMissingDirectoryRetrySeconds,
            repeating: profileMissingDirectoryRetrySeconds,
            leeway: .milliseconds(250)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let missing = self.source == nil
            guard missing else { return }
            self.installSource()
            self.reload()
        }
        timer.resume()
        retryTimer = timer
    }

    /// Read the file and forward a changed profile once. A missing or
    /// unreadable file keeps the last applied profile.
    private func reload() {
        guard let next = readProfileFile(path) else { return }
        let candidate = profileChangeCandidate(
            lastApplied: lastApplied,
            fileProfile: next
        )
        guard let candidate else { return }
        lastApplied = candidate
        onProfile(candidate)
    }
}

/// Reads `{"profile":"far|shirt|close|off"}` written by the app. Returning nil
/// for an unknown/missing file keeps the last known profile instead of
/// silently disabling processing.
func readProfileFile(_ path: String) -> AudioProfile? {
    guard let data = FileManager.default.contents(atPath: path),
          let object = try? JSONSerialization.jsonObject(with: data),
          let map = object as? [String: Any],
          let raw = map["profile"] as? String,
          let profile = AudioProfile(rawValue: raw.lowercased()) else {
        return nil
    }
    return profile
}
