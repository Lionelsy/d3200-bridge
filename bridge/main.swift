import Foundation
import AVFoundation
import CoreAudio

// Ignore SIGPIPE before anything can write: the parent app may close its end
// of stderr (or stdout) while the helper is still draining audio, and the
// default disposition would terminate the process mid-session. The stderr
// helpers below also avoid `FileHandle`, which raises an Objective-C exception
// on EPIPE even with the signal ignored.
_ = signal(SIGPIPE, SIG_IGN)

/// Reads raw PCM16 LE mono 48 kHz from stdin and plays it into a named
/// CoreAudio output device. The default is "soundcore Work", the virtual
/// microphone published by the D3200Mic driver — not the Bluetooth device that
/// broadcasts the same name.

/// Device IDs from the system-wide device list.
func allAudioDeviceIDs() -> [AudioDeviceID] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: 0
    )
    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
    ) == noErr else { return [] }

    let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    guard count > 0 else { return [] }
    var devices = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &devices
    ) == noErr else { return [] }
    return devices
}

/// Device IDs owned by the HAL plug-in with `bundleID`.
///
/// Device names are not unique across HAL plug-ins: the Bluetooth device and
/// the virtual microphone share "soundcore Work", and the earliest D3200
/// driver (soundcoreWork.driver) used that display name too. Resolving the
/// plug-in first, then its device list, binds the helper to the current driver
/// instead of whichever same-named device CoreAudio enumerates first.
func pluginAudioDeviceIDs(bundleID: String) -> [AudioDeviceID] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyPlugInList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: 0
    )
    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
    ) == noErr else { return [] }

    let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
    guard count > 0 else { return [] }
    var plugins = [AudioObjectID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &plugins
    ) == noErr else { return [] }

    for plugin in plugins {
        var bundleAddress = AudioObjectPropertyAddress(
            mSelector: kAudioPlugInPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: 0
        )
        var bundle: Unmanaged<CFString>?
        var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(
            plugin, &bundleAddress, 0, nil, &bundleSize, &bundle
        ) == noErr,
            let cf = bundle?.takeRetainedValue(),
            (cf as String) == bundleID
        else { continue }

        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioPlugInPropertyDeviceList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: 0
        )
        var listSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            plugin, &listAddress, 0, nil, &listSize
        ) == noErr else { continue }

        let deviceCount = Int(listSize) / MemoryLayout<AudioDeviceID>.size
        guard deviceCount > 0 else { continue }
        var devices = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            plugin, &listAddress, 0, nil, &listSize, &devices
        ) == noErr else { continue }
        return devices
    }
    return []
}

func audioDeviceName(_ device: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceNameCFString,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: 0
    )
    var name: Unmanaged<CFString>?
    var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(
        device, &address, 0, nil, &nameSize, &name
    ) == noErr, let cf = name?.takeRetainedValue() else { return nil }
    return cf as String
}

/// Resolves `target` among the devices of one HAL plug-in.
///
/// When `pluginBundleID` is non-nil only that plug-in's device list is
/// searched; nil keeps the historical system-wide name scan for debugging.
func findAudioDevice(named target: String, pluginBundleID: String?) -> AudioDeviceID? {
    let devices: [AudioDeviceID]
    if let pluginBundleID {
        devices = pluginAudioDeviceIDs(bundleID: pluginBundleID)
    } else {
        devices = allAudioDeviceIDs()
    }
    for device in devices {
        if audioDeviceName(device) == target { return device }
    }
    return nil
}

/// True when any HAL device carries `target`, regardless of plug-in. Used only
/// to explain a failed plug-in-bound lookup.
func audioDeviceNameExists(_ target: String) -> Bool {
    allAudioDeviceIDs().contains { audioDeviceName($0) == target }
}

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
            dropsSinceRestart = 0
            lastDropAt = nil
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

// ---------------------------------------------------------------------------
// Logging. Every diagnostic line is serialized through one queue instead of
// being written on whatever thread logged. A single stderr write used to run
// on the audio input queue, so a parent that stopped reading the pipe could
// hold up scheduling and the queue controller. The queue is bounded: beyond
// `maxPending` lines are dropped and counted, and the next admitted line
// reports the loss, so a silent reader cannot grow memory without limit.
// Deliberate exit paths flush the queue first so the last marker is not lost
// to process exit.
// ---------------------------------------------------------------------------

/// Admission control for the asynchronous log queue. Pure so `--self-test`
/// can prove the bound without starting threads.
struct LogBackpressure {
    static let maxPending = 1024

    private(set) var pending = 0
    private(set) var dropped = 0

    /// Returns true when the line was admitted to the queue.
    mutating func admit() -> Bool {
        if pending >= Self.maxPending {
            dropped += 1
            return false
        }
        pending += 1
        return true
    }

    /// One queued line reached the writer (successfully or not).
    mutating func finish() {
        if pending > 0 { pending -= 1 }
    }

    /// Returns and clears the number of lines dropped since the last report.
    mutating func takeDropped() -> Int {
        let count = dropped
        dropped = 0
        return count
    }
}

/// Writes one stderr line with POSIX `write(2)`.
///
/// `FileHandle.write` raises an Objective-C exception when the reader closed
/// the pipe ("Broken pipe"), which aborts the process even after SIGPIPE is
/// ignored; `write(2)` merely returns EPIPE, and a closed log must never take
/// the audio path down with it. Short lines are atomic for pipes, and a partial
/// write is retried before the line is considered done.
func writeStderrLine(_ s: String) {
    let bytes = Array((s + "\n").utf8)
    bytes.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        var offset = 0
        while offset < buffer.count {
            let written = Darwin.write(STDERR_FILENO, base + offset, buffer.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                return
            }
        }
    }
}

let logQueue = DispatchQueue(label: "pcm2blackhole.log")
let logLock = NSLock()
var logBackpressure = LogBackpressure()

func writeLog(_ s: String) {
    logLock.lock()
    let admitted = logBackpressure.admit()
    logLock.unlock()
    guard admitted else { return }
    logQueue.async {
        writeStderrLine(s)
        logLock.lock()
        logBackpressure.finish()
        let dropped = logBackpressure.takeDropped()
        logLock.unlock()
        if dropped > 0 {
            writeStderrLine("(log queue dropped \(dropped) line(s))")
        }
    }
}

/// Wait (bounded) until every line enqueued so far has reached the writer.
/// Only deliberate exit paths call this; never the audio render path. The
/// timeout keeps a stalled stderr reader from hanging shutdown forever.
func flushLogs(timeout: TimeInterval = 2.0) {
    let drained = DispatchSemaphore(value: 0)
    logQueue.async { drained.signal() }
    _ = drained.wait(timeout: .now() + timeout)
}

// ---------------------------------------------------------------------------
// Command line. All validation happens here, before findAudioDevice(), so a
// typo cannot be mistaken for a device name (the old parser silently treated
// `--tcp` or `--parent_pid` as the output device and reported "device not
// found", which hid the real mistake and hung around until the TCP retry).
// ---------------------------------------------------------------------------

struct BridgeOptions {
    /// Display name of the virtual microphone published by the D3200Mic
    /// driver. The Bluetooth device deliberately broadcasts the same name, so
    /// selection also filters by plug-in bundle ID (see findAudioDevice).
    static let defaultDeviceName = "soundcore Work"
    /// HAL plug-in that owns the virtual microphone. Keep in sync with
    /// kPlugIn_BundleID in blackhole-src/BlackHole/BlackHole.c and
    /// PRODUCT_BUNDLE_IDENTIFIER in blackhole-src/BlackHole.xcodeproj.
    static let defaultPluginBundleID = "io.github.lionelsy.d3200mic.driver"

    var targetName = BridgeOptions.defaultDeviceName
    var tcpSpec: String?
    var profileSpec: String?
    var profileFile: String?
    var parentPid: pid_t?
    var selfTest = false
    /// Idle sleep for the readback monitor. Off by default: the monitor keeps
    /// running exactly as before, and the app appends the flag only when the
    /// user turns the corresponding setting on.
    var monitorIdleSleep = false
}

func parseTCP(_ spec: String) -> (host: String, port: UInt16)? {
    let parts = spec.split(separator: ":")
    guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
    return (String(parts[0]), port)
}

func cliError(_ message: String) -> Never {
    writeStderrLine("[Bridge] \(message)")
    exit(1)
}

func parseArguments(_ cli: [String]) -> BridgeOptions {
    var options = BridgeOptions()
    var index = 1

    while index < cli.count {
        let argument = cli[index]

        if argument == "--self-test" {
            options.selfTest = true
            index += 1
            continue
        }

        // Value-free boolean, parsed before the positional guard like
        // `--self-test`: an unknown option still reaches cliError below.
        if argument == "--monitor-idle-sleep" {
            options.monitorIdleSleep = true
            index += 1
            continue
        }

        guard argument.hasPrefix("--") else {
            // Positional argument: output device name.
            options.targetName = argument
            index += 1
            continue
        }

        let name: String
        let inlineValue: String?
        if let equals = argument.firstIndex(of: "=") {
            name = String(argument[..<equals])
            inlineValue = String(argument[argument.index(after: equals)...])
        } else {
            name = argument
            inlineValue = nil
        }

        switch name {
        case "--tcp", "--profile", "--profile-file", "--parent-pid":
            let value: String
            if let inlineValue {
                value = inlineValue
            } else {
                guard index + 1 < cli.count else {
                    cliError("missing value for \(name)")
                }
                value = cli[index + 1]
                index += 1
            }
            index += 1

            switch name {
            case "--tcp":
                guard parseTCP(value) != nil else {
                    cliError("bad --tcp value: \(value)")
                }
                options.tcpSpec = value
            case "--profile":
                options.profileSpec = value
            case "--profile-file":
                options.profileFile = value
            default:
                guard let pid = pid_t(value), pid > 0 else {
                    cliError("bad --parent-pid value")
                }
                options.parentPid = pid
            }
        default:
            cliError("unknown option: \(argument)")
        }
    }

    return options
}

// --- Parent watchdog -------------------------------------------------------
// The app passes its own PID. When it dies the helper must not keep holding
// the virtual device, so poll `kill(pid, 0)` and exit on ESRCH.
//
// Deliberately self-contained (no writeLog) and on its own queue: it must keep
// firing even while the audio queue is draining or blocked inside a CoreAudio
// call, so the helper cannot outlive the app that owns the virtual device.
var parentWatchdogTimer: DispatchSourceTimer?

func startParentWatchdog(_ parentPid: pid_t) -> DispatchSourceTimer {
    let parentQueue = DispatchQueue(label: "pcm2blackhole.parent")
    let timer = DispatchSource.makeTimerSource(queue: parentQueue)
    var warnedEPERM = false
    timer.schedule(
        deadline: .now() + 2.0,
        repeating: 2.0,
        leeway: .milliseconds(250)
    )
    timer.setEventHandler {
        errno = 0
        let alive = kill(parentPid, 0)
        // Read errno before any other call can clobber it.
        let checkErrno = errno
        if alive == 0 { return }
        switch checkErrno {
        case EPERM:
            // Permission denied does not mean "gone". Under the app sandbox
            // this may be permanent, which makes the watchdog inert; say so
            // once so the log cannot be mistaken for a working guard.
            if !warnedEPERM {
                warnedEPERM = true
                let message = "[Bridge] parent check EPERM; treating as alive "
                    + "(watchdog may be inert under sandbox)\n"
                _ = message.withCString { write(STDERR_FILENO, $0, strlen($0)) }
            }
        case ESRCH:
            // Best-effort stderr write, then leave immediately: the parent is
            // gone, so draining or stopping CoreAudio here only delays exit.
            let message = "[Bridge] parent \(parentPid) gone; exiting\n"
            _ = message.withCString { write(STDERR_FILENO, $0, strlen($0)) }
            exit(0)
        default:
            // Unknown errno: treat as alive rather than dropping audio.
            return
        }
    }
    timer.resume()
    return timer
}

let options = parseArguments(CommandLine.arguments)
if options.selfTest {
    exit(runSelfTest() ? 0 : 1)
}

let targetName = options.targetName
let tcpSpec = options.tcpSpec
let profileSpec = options.profileSpec
let profileFile = options.profileFile
let parentPidArg = options.parentPid
let tcpEndpoint: (host: String, port: UInt16)? = tcpSpec.flatMap { parseTCP($0) }

if let ppid = parentPidArg, ppid > 0 {
    parentWatchdogTimer = startParentWatchdog(ppid)
}

guard let deviceID = findAudioDevice(
    named: targetName,
    pluginBundleID: BridgeOptions.defaultPluginBundleID
) else {
    writeStderrLine("device not found: \(targetName)")
    if audioDeviceNameExists(targetName) {
        let message = "[Bridge] a device named \"\(targetName)\" exists but was not found under plug-in "
            + "\(BridgeOptions.defaultPluginBundleID); a legacy or unrelated driver may own that name."
        writeStderrLine(message)
    }
    exit(1)
}

let engine = AVAudioEngine()
let player = AVAudioPlayerNode()
engine.attach(player)

// Access outputNode first so the engine builds the output side of the graph,
// then point it at the target device. Doing this before prepare()/start()
// avoids the "inputNode != nullptr || outputNode != nullptr" assertion.
do {
    try engine.outputNode.auAudioUnit.setDeviceID(deviceID)
} catch {
    writeStderrLine("setDeviceID failed: \(error)")
    exit(1)
}

let inputFormat = AVAudioFormat(
    commonFormat: .pcmFormatInt16,
    sampleRate: 48000,
    channels: 1,
    interleaved: true
)!
let outputFormat = engine.outputNode.outputFormat(forBus: 0)

// The mixer resamples mono 48 kHz PCM to the device's native rate/channels.
engine.connect(player, to: engine.mainMixerNode, format: inputFormat)
engine.prepare()

do {
    try engine.start()
} catch {
    writeStderrLine("engine start failed: \(error)")
    exit(1)
}
// Do not start the player yet: its sample time advances while playing even
// with nothing scheduled, which would make the queue counter read negative.
// The first schedule() starts it and anchors the counters at zero.
writeStderrLine(
    "pcm2blackhole ready: \(targetName) id=\(deviceID) out=\(outputFormat.sampleRate)Hz/\(outputFormat.channelCount)ch"
)

// Player/engine state below is mutated on `queue` only. Cross-thread flags
// (shutdown, restart state, device id) are protected by `stateLock`; timers
// and notifications dispatch their work to `queue` instead of touching
// CoreAudio state directly.
let stateLock = NSLock()
let bufferLock = NSLock()
let queue = DispatchQueue(label: "pcm2blackhole.input")
let queueKey = DispatchSpecificKey<UInt8>()
queue.setSpecific(key: queueKey, value: 1)

/// The AudioObjectID is not stable across driver reloads or coreaudiod
/// restarts, so the id used by the output engine and the monitor is mutable.
/// `stateLock` protects it; CoreAudio calls always receive a local copy.
var currentDeviceID = deviceID
var engineUnavailable = false
var restartPending = false
var restartAgain = false
var shuttingDown = false
var loggedRestartAgain = false
var restartPolicy = RestartPolicy()
var pendingRestartWork: DispatchWorkItem?
/// Milliseconds the in-flight `performRestart()` has spent so far. It is
/// appended to the existing restart result lines (their prefixes are health
/// markers) so a multi-second engine restart is visible without adding a new
/// marker. Written and read on `queue` only.
var restartElapsedMs = 0

var lastScheduleAt: Date?
var scheduleCount = 0
var lastRenderedSample: AVAudioFramePosition = -1
var stalledChecks = 0

// --- Output queue control -------------------------------------------------
// Frames handed to the player minus frames it has actually rendered. This is
// the only reliable measure of how old the audio at the virtual device is.
// Scheduling totals compared with wall time cannot see a transient render
// deficit (device reconfiguration, CPU stall): that deficit stays queued
// forever and used to add seconds to the latency of every later sample.
// `queueAccounting` also discards unscheduled timeline advance so an idle
// player cannot hide a later burst's backlog.
let queueTargetMs: Double = QueueDecision.targetMs
var queueAccounting = RenderQueueAccounting()
var queueDecision = QueueDecision()
var bufferTracker = BufferGenerationTracker()
var lastQueueLogAt = Date.distantPast
let resampler = DriftResampler()

// Readback watchdog state. The engine can keep "rendering" into a HAL stream
// that no longer delivers audio (seen after default-device switches), so the
// only reliable check is to capture the device from the same process and see
// whether the audio we wrote actually comes back.
var lastLoudOutAt = Date.distantPast
var lastHeardAt = Date.distantPast
/// Start of the current contiguous loud run. A pause longer than
/// `noHearLoudWindowSeconds` starts a new run, which gets a fresh readback
/// grace so the monitor's ~85 ms tap latency is not mistaken for device silence.
var loudRunStartAt = Date.distantPast
let probeLock = NSLock()
let probeThreshold: Float = 0.01        // about -40 dBFS
let outgoingThreshold: Int16 = 328      // about -40 dBFS in PCM16

// Readback-monitor idle-sleep state. `lastAudioAt` is the uptime of the last
// PCM block that arrived (buffered, dropped and unavailable blocks included),
// so a resumed stream can never be mistaken for an idle one. The sleep gate,
// the pre-roll release and the self-check all read the same clock.
var lastAudioAt: TimeInterval = ProcessInfo.processInfo.systemUptime
/// `queueAccounting.pendingFrames`, mirrored under `stateLock` so threads
/// other than the audio queue see the same number as the queue controller.
var pendingAudioFrames: Int64 = 0
/// True while a TCP socket or stdin is installed. Without a live input source
/// no audio can arrive, so the helper must not stop its monitor.
var inputSourceInstalled = false
var monitorSleeper = MonitorSleepState(enabled: options.monitorIdleSleep)
/// Uptime of the last successful monitor arm; the config-change cooldown and
/// ordering checks compare against it.
var lastMonitorArmedAt: TimeInterval = 0
var monitorRebindPending = false
var lastIdleSelfCheckAt: TimeInterval = 0
var idleSelfCheckPending = false
/// Player buffers are recycled through a bounded pool (audio queue only, under
/// `bufferLock`); a missing buffer is allocated instead of stalling.
var audioBufferPool = ReusablePool<AVAudioPCMBuffer>(limit: 3)
/// Pre-roll gate state: armed only for a sleep -> wake transition, then filled
/// and released on the audio queue.
var prerollGate = PrerollGate()
var prerollChunks: [Data] = []
var prerollTimer: DispatchSourceTimer?
var prerollDraining = false
var idleSelfCheckTimer: DispatchSourceTimer?
var monitorConfigObserver: NSObjectProtocol?
/// Kept alive for the process lifetime: its timers and event source stop
/// working once it is released.
var profileWatcher: ProfileFileWatcher?
/// CoreAudio listener blocks must stay alive while registered.
var hardwareListenerBlocks: [AudioObjectPropertyListenerBlock] = []

/// Re-anchor the queue counters after the player's timeline restarted. Calling
/// player.stop() discards every scheduled buffer *and* resets playerTime to
/// zero; without resetting the timeline anchor the render counter would stop
/// advancing forever and every later check would see the same phantom backlog.
func resetQueueAccounting() {
    queueAccounting.reset()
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

var initialProfile = AudioProfile.parse(profileSpec)
if let path = profileFile, let fromFile = readProfileFile(path) {
    initialProfile = fromFile
}
let processor = BridgeDsp(profile: initialProfile)
writeLog("[Bridge] audio profile=\(initialProfile.rawValue)")

struct EngineStartFailure {
    let stage: String
    let error: NSError
}

enum RestartAttemptResult {
    case success
    case failure(EngineStartFailure)
}

/// setDeviceID + engine.start. A failure is reported with NSError.domain/code
/// (not an OSStatus number) so the log identifies the actual failing API.
func setEngineDeviceAndStart(_ deviceID: AudioDeviceID) -> RestartAttemptResult {
    do {
        try engine.outputNode.auAudioUnit.setDeviceID(deviceID)
    } catch {
        return .failure(EngineStartFailure(stage: "setDeviceID", error: error as NSError))
    }
    do {
        try engine.start()
    } catch {
        return .failure(EngineStartFailure(stage: "start", error: error as NSError))
    }
    return .success
}

/// Queue a restart if the policy allows one now. Returns false when a restart
/// is already in flight or the current failure backoff has not elapsed, so
/// callers do not log a "restart" line for requests that were dropped.
@discardableResult
func requestRestart(reason: String? = nil) -> Bool {
    let now = Date()
    stateLock.lock()
    if shuttingDown {
        stateLock.unlock()
        // Shutdown owns teardown; make sure a queued backoff retry cannot
        // start another engine after the drain begins.
        queue.async {
            pendingRestartWork?.cancel()
            pendingRestartWork = nil
        }
        return false
    }
    if restartPending {
        stateLock.unlock()
        return false
    }
    guard restartPolicy.canAttempt(now: now, shuttingDown: false) else {
        stateLock.unlock()
        return false
    }
    restartPending = true
    stateLock.unlock()

    if let reason {
        writeLog("[Bridge] \(reason) -> restart")
    }
    queue.async { performRestart() }
    return true
}

func scheduleRestartRetry(at date: Date) {
    pendingRestartWork?.cancel()
    let delay = max(0, date.timeIntervalSinceNow)
    let work = DispatchWorkItem {
        pendingRestartWork = nil
        _ = requestRestart()
    }
    pendingRestartWork = work
    queue.asyncAfter(deadline: .now() + delay, execute: work)
}

func handleRestartFailure(_ failure: EngineStartFailure) {
    stateLock.lock()
    engineUnavailable = true
    restartPending = false
    let shouldExit = restartPolicy.recordFailure(now: Date())
    let failures = restartPolicy.consecutiveFailures
    let nextAttempt = restartPolicy.nextAttemptAt
    stateLock.unlock()

    writeLog(
        "[Bridge] engine restart failed (stage=\(failure.stage) "
            + "domain=\(failure.error.domain) code=\(failure.error.code)) "
            + "elapsed=\(restartElapsedMs)ms"
    )

    if shouldExit {
        writeLog("[Bridge] engine restart failed \(failures) times; exiting")
        flushLogs()
        exit(1)
    }
    if let nextAttempt {
        scheduleRestartRetry(at: nextAttempt)
    }
}

func finishRestartSuccess(rebindMonitor: Bool) {
    stateLock.lock()
    if shuttingDown {
        restartPending = false
        stateLock.unlock()
        return
    }
    engineUnavailable = false
    restartPolicy.resetAfterSuccess()
    restartPending = false
    let runAgain = restartAgain
    restartAgain = false
    loggedRestartAgain = false
    // The device may have been re-resolved on an earlier failed attempt, so
    // compare the monitor's binding with the id used by the successful start
    // instead of trusting only this attempt's local flag.
    let needsMonitorRebind = rebindMonitor || monitorBoundDeviceID != currentDeviceID
    stateLock.unlock()

    // The app maps `engine restart failed` to 异常; this line is the only
    // evidence that the retry ladder recovered without a helper respawn, so
    // health can return to 正常 instead of waiting for the next exit. The
    // elapsed field stays after the marker text so every prefix match is
    // unchanged.
    writeLog("[Bridge] engine restart succeeded (elapsed=\(restartElapsedMs)ms)")

    pendingRestartWork?.cancel()
    pendingRestartWork = nil

    player.play()
    // stop() discarded everything that was queued and restarted the player
    // timeline, so both sides of the queue metric start from zero again.
    resetQueueAccounting()
    lastRenderedSample = -1
    stalledChecks = 0
    lastScheduleAt = nil
    queueDecision.noteRestartSuccess()
    resampler.reset()
    // Drop DSP history (2 ms lookahead, filter/AGC state) so audio from
    // before the engine outage cannot replay after the restart.
    processor.reset()

    bufferLock.lock()
    bufferTracker.restartSucceeded()
    bufferLock.unlock()

    // Give the freshly started graph a moment before judging it silent, and
    // require new loud outgoing audio before the next readback verdict. This
    // happens only on success: a failed restart must not refresh the watchdog
    // timestamps, or no-hear would never fire while the engine stays down.
    probeLock.lock()
    lastHeardAt = Date()
    lastLoudOutAt = Date.distantPast
    loudRunStartAt = Date.distantPast
    probeLock.unlock()

    if needsMonitorRebind {
        rebindMonitorOnMain()
    }
    if runAgain {
        _ = requestRestart()
    }
}

/// Full rebuild of the output graph. Recovers from engines that macOS has
/// silently stopped or whose player stopped advancing after a device change.
///
/// On failure the AudioObjectID is re-resolved by name once (driver reloads
/// and coreaudiod restarts invalidate the old id); only then does the failure
/// consume a backoff step. The fifth consecutive failure exits so the app's
/// BridgeService can spawn a fresh helper with a fresh process lifetime.
func performRestart() {
    // A wedged driver can make any of the CoreAudio calls below block for
    // seconds; measuring the attempt makes a 3 s stall distinguishable from a
    // slow retry ladder in the field log.
    let restartStartedAt = Date()
    stateLock.lock()
    if shuttingDown {
        restartPending = false
        stateLock.unlock()
        return
    }
    var deviceID = currentDeviceID
    stateLock.unlock()

    player.stop()
    engine.stop()

    var result = setEngineDeviceAndStart(deviceID)
    var rebindMonitor = false

    if case .failure(let firstFailure) = result {
        writeLog(
            "[Bridge] engine restart attempt failed (stage=\(firstFailure.stage) "
                + "domain=\(firstFailure.error.domain) code=\(firstFailure.error.code)); "
                + "re-resolving device"
        )
        if let resolved = findAudioDevice(
            named: targetName,
            pluginBundleID: BridgeOptions.defaultPluginBundleID
        ) {
            if resolved != deviceID {
                writeLog("[Bridge] device re-resolved \(deviceID) -> \(resolved)")
                stateLock.lock()
                currentDeviceID = resolved
                stateLock.unlock()
                rebindMonitor = true
            }
            deviceID = resolved
            result = setEngineDeviceAndStart(deviceID)
        }
    }

    restartElapsedMs = Int(
        (Date().timeIntervalSince(restartStartedAt) * 1000).rounded()
    )
    switch result {
    case .success:
        finishRestartSuccess(rebindMonitor: rebindMonitor)
    case .failure(let failure):
        handleRestartFailure(failure)
    }
}

/// If the player's render position has not advanced across two checks (~4 s),
/// the graph is wedged even though isRunning may still be true.
func checkRendering() {
    stateLock.lock()
    let unavailable = engineUnavailable || shuttingDown || restartPending
    stateLock.unlock()
    if unavailable { return }

    if !engine.isRunning {
        _ = requestRestart(reason: "watchdog: engine not running")
        return
    }
    guard let nodeTime = player.lastRenderTime,
          let playerTime = player.playerTime(forNodeTime: nodeTime) else {
        _ = requestRestart(reason: "watchdog: no render time")
        return
    }
    if playerTime.sampleTime == lastRenderedSample {
        stalledChecks += 1
    } else {
        lastRenderedSample = playerTime.sampleTime
        stalledChecks = 0
    }
    if stalledChecks >= 2 {
        _ = requestRestart(reason: "watchdog: render stalled")
    }
}

// ---------------------------------------------------------------------------
// Readback monitor: a second engine that captures the same device. Audio we
// schedule goes out through the output engine and comes back through this
// input stream, so a silent input while we are sending loud audio is a true
// "the HAL is no longer delivering our output" signal.
// ---------------------------------------------------------------------------
/// The readback monitor engine. Recreated on wake when idle sleep is enabled:
/// macOS keeps the process's microphone-in-use attribution until every
/// AVAudioEngine using the device is deallocated, even after stop(). Releasing
/// the engine while asleep is what lets the orange microphone indicator clear.
var monitor: AVAudioEngine?
var monitorReady = false
var monitorTapInstalled = false
var monitorBoundDeviceID: AudioDeviceID = 0
var monitorEverDelivered = false
var lastMonitorTapAt: Date?
var noHearRestarts = 0
var noHearPermissionDeniedLogged = false
var noHearPermissionWaitStartedAt: Date?
var noHearDeliveryWaitStartedAt: Date?
var lastPermissionRetryAt: Date?
/// Monotonic id of the current monitor arm (probeLock). Every new tap bumps
/// it, so a callback from a tap installed for an earlier arm — including one
/// that arrives after sleep or rebind cleared the delivery proof — cannot mark
/// the current arm as delivered.
var monitorArmGeneration: UInt64 = 0

func microphonePermission() -> NoHearPermission {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
        return .authorized
    case .denied:
        return .denied
    case .restricted:
        return .restricted
    case .notDetermined:
        return .notDetermined
    @unknown default:
        return .denied
    }
}

/// Drop the configuration observer for the monitor engine that is about to be
/// released or replaced.
func removeMonitorConfigObserver() {
    if let observer = monitorConfigObserver {
        NotificationCenter.default.removeObserver(observer)
        monitorConfigObserver = nil
    }
}

/// Observe configuration changes on the current monitor engine when idle sleep
/// is enabled. A fresh engine gets a fresh observer; the default path (no
/// flag) registers nothing.
func registerMonitorConfigObserver() {
    removeMonitorConfigObserver()
    if options.monitorIdleSleep, let monitor {
        monitorConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: monitor,
            queue: nil
        ) { _ in
            // Deliver on the main queue without OperationQueue.main retaining
            // pending notifications (and their engine object) across sleep.
            DispatchQueue.main.async { handleMonitorConfigurationChange() }
        }
    }
}

@discardableResult
func startMonitor() -> Bool {
    if monitor == nil {
        monitor = AVAudioEngine()
        registerMonitorConfigObserver()
    }
    guard let monitor = monitor else { return false }
    stateLock.lock()
    let deviceID = currentDeviceID
    let boundID = monitorBoundDeviceID
    stateLock.unlock()

    // A monitor that is still running on an outdated id must be stopped
    // before re-pointing it; merely changing the property while running is
    // not reliable.
    if monitor.isRunning && boundID != deviceID {
        monitor.stop()
    }
    let wasRunning = monitor.isRunning
    // Whether the monitor was ready before this call. A monitor that stayed
    // running while a start failed (for example an invalid input format, which
    // leaves the engine's isRunning untouched) must still re-announce
    // `monitor listening` on recovery: the app clears its degraded readback
    // state only from that line, not from later successful start attempts.
    let wasReady = monitorReady
    do {
        // Re-setting the device on a running engine is unnecessary and can
        // briefly disturb the capture stream; only do it when (re)starting.
        if !wasRunning {
            try monitor.inputNode.auAudioUnit.setDeviceID(deviceID)
        }
        let mf = monitor.inputNode.inputFormat(forBus: 0)
        // A device that is mid-reload or gone reports a zero/NaN sample rate or
        // a zero channel count. installTap raises an Objective-C exception for
        // such a format, which Swift cannot catch and which terminates the
        // helper, so treat it as an ordinary start failure and retry later.
        guard isValidMonitorFormat(
            sampleRate: mf.sampleRate,
            channelCount: Int(mf.channelCount)
        ) else {
            monitorReady = false
            writeLog(
                "[Bridge] monitor start failed: invalid input format "
                    + "\(mf.sampleRate)Hz/\(mf.channelCount)ch"
            )
            return false
        }
        // Rebuild the tap against the format read above. A tap installed while
        // the device was mid-reload can stay bound to a stale format and never
        // deliver, and skipping installTap on a retry would keep that stale tap
        // for the lifetime of the process. removeTap/installTap are both legal
        // while the monitor engine is running.
        if monitorTapInstalled {
            monitor.inputNode.removeTap(onBus: 0)
            monitorTapInstalled = false
        }
        // Every arm gets a fresh generation: only a callback carrying it may
        // update the delivery proof, so a late callback from the previous tap
        // cannot claim the new arm. With idle sleep enabled the proof is also
        // reset, because the sleep gate must only trust this arm; the default
        // path keeps its historical flags untouched.
        probeLock.lock()
        monitorArmGeneration &+= 1
        let armGeneration = monitorArmGeneration
        if options.monitorIdleSleep {
            monitorEverDelivered = false
            lastMonitorTapAt = nil
        }
        probeLock.unlock()
        monitor.inputNode.installTap(onBus: 0, bufferSize: 4096, format: mf) { buf, _ in
            // Record delivery before the channel-data guard: even a silent
            // (all-zero) buffer proves the tap itself is alive, which is
            // exactly what the no-hear gate needs to distinguish a sandbox
            // muted monitor from a silent device.
            probeLock.lock()
            let deliveredGeneration = monitorArmGeneration
            if deliveredGeneration == armGeneration {
                lastMonitorTapAt = Date()
                monitorEverDelivered = true
            }
            probeLock.unlock()

            guard let ch = buf.floatChannelData else { return }
            var peak: Float = 0
            let n = Int(buf.frameLength)
            for c in 0..<Int(buf.format.channelCount) {
                let p = ch[c]
                for i in 0..<n {
                    let v = abs(p[i])
                    if v > peak { peak = v }
                }
            }
            if peak > probeThreshold {
                probeLock.lock()
                lastHeardAt = Date()
                probeLock.unlock()
            }
        }
        monitorTapInstalled = true
        if !monitor.isRunning {
            try monitor.start()
        }
        monitorReady = true
        stateLock.lock()
        monitorBoundDeviceID = deviceID
        lastMonitorArmedAt = ProcessInfo.processInfo.systemUptime
        stateLock.unlock()
        if !wasRunning || !wasReady {
            probeLock.lock()
            lastHeardAt = Date()
            probeLock.unlock()
            writeLog("[Bridge] monitor listening on \(targetName) \(mf.sampleRate)Hz/\(mf.channelCount)ch")
        }
        return true
    } catch {
        monitorReady = false
        // Do not leave a tap from the failed attempt behind: the next attempt
        // would skip installTap and could never recover a deliverable tap.
        if monitorTapInstalled {
            monitor.inputNode.removeTap(onBus: 0)
            monitorTapInstalled = false
        }
        writeLog("[Bridge] monitor start failed: \(error)")
        return false
    }
}

/// Rebuild the monitor against the current device id. Must run on the main
/// queue (the only place that owns monitorReady/tap installation).
func rebindMonitor() {
    stateLock.lock()
    let sleepMode = monitorSleeper.mode
    stateLock.unlock()
    // A sleeping session owns its own arm/release cycle: a rebind here would
    // silently restart the monitor the sleep just stopped (an engine restart
    // that finishes while asleep reaches this through rebindMonitorOnMain).
    guard sleepMode == .awake else { return }
    monitor?.stop()
    if monitorTapInstalled {
        monitor?.inputNode.removeTap(onBus: 0)
        monitorTapInstalled = false
    }
    monitorReady = false
    stateLock.lock()
    monitorBoundDeviceID = 0
    stateLock.unlock()
    probeLock.lock()
    monitorEverDelivered = false
    lastMonitorTapAt = nil
    lastHeardAt = Date()
    loudRunStartAt = Date.distantPast
    probeLock.unlock()
    noHearRestarts = 0
    noHearDeliveryWaitStartedAt = nil
    startMonitor()
}

func rebindMonitorOnMain() {
    if Thread.isMainThread {
        rebindMonitor()
    } else {
        DispatchQueue.main.async { rebindMonitor() }
    }
}

// ---------------------------------------------------------------------------
// Idle sleep / wake / pre-roll / self-check. The monitor engine, its tap and
// `monitorReady` are owned by the main queue; the pre-roll gate, the wake
// timeout and the audio buffer pool live on the audio queue; the state machine
// itself is protected by `stateLock`. The output engine and the TCP socket are
// never touched here — only the capture side stops.
// ---------------------------------------------------------------------------

/// True when the current monitor arm has delivered at least one tap callback.
func monitorTapHasDelivered() -> Bool {
    probeLock.lock()
    defer { probeLock.unlock() }
    return monitorEverDelivered
}

/// Ask the state machine to leave a sleeping (or self-checking) state.
///
/// Returns true only for the sleep -> wake transition, which is the one moment
/// the pre-roll gate may be armed. Runs on any thread; the monitor work is
/// dispatched to the main queue.
@discardableResult
func requestMonitorWake() -> Bool {
    stateLock.lock()
    if shuttingDown {
        stateLock.unlock()
        return false
    }
    let request = monitorSleeper.requestWake(
        now: ProcessInfo.processInfo.systemUptime
    )
    stateLock.unlock()
    switch request {
    case .startMonitor:
        // Every sleep -> wake transition gets the audio-side watchdog that
        // owns the bounded wake timeout. The pre-roll gate arms it as well,
        // but the 1 Hz fallback and the one-shot input-source trigger wake the
        // monitor without arming that gate, and a wake that never completes
        // must still be fused.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            startPrerollPolling()
        } else {
            queue.async { startPrerollPolling() }
        }
        DispatchQueue.main.async { performMonitorWake() }
        return true
    case .leaveSelfCheck:
        // Real audio arrived while the monitor was being self-checked. The
        // monitor is already running, so only the window has to end.
        DispatchQueue.main.async { cancelIdleSelfCheck() }
        return false
    case .none:
        return false
    }
}

/// Complete a sleep -> wake transition by re-arming the monitor (main queue).
/// A monitor that is still running counts as a successful wake and is not
/// torn down, so a fast reconnect rebuilds no tap and delays nothing twice.
func performMonitorWake() {
    stateLock.lock()
    let stop = shuttingDown
    let mode = monitorSleeper.mode
    stateLock.unlock()
    guard !stop, mode == .waking else { return }
    var succeeded = monitorReady && (monitor?.isRunning ?? false)
    if !succeeded {
        // A failure already logged the existing `monitor start failed` line.
        succeeded = startMonitor()
    }
    stateLock.lock()
    monitorSleeper.finishWake(succeeded: succeeded)
    stateLock.unlock()
    if !succeeded {
        // Fuse the feature for this process; the regular `monitor stopped ->
        // restart` path keeps retrying, so the watchdog is not left off.
        writeLog("[Bridge] monitor wake failed; sleep disabled for this helper")
        queue.async { releasePreroll(nil, current: nil) }
    }
}

/// Stop the readback monitor for an idle stream (main queue, which owns the
/// tap and monitorReady) and release its engine. Deallocating the engine is
/// what lets macOS drop the process's microphone-in-use attribution; stopping
/// it while the output engine keeps the same virtual device running does not.
/// Exactly one `monitor sleeping` line is written per sleep round; the state
/// machine has already moved to `.sleeping` and the guard below re-reads it.
///
/// Why re-reading is enough instead of migrating the state here: the only
/// transition out of `.sleeping` is `requestWake` on the audio queue, which
/// sets `.waking` and posts this teardown's counterpart (`performMonitorWake`)
/// to the main queue. This function and that wake both run on the main queue,
/// so they cannot interleave. A wake that lands after the guard is queued
/// behind this block: the monitor is stopped, then re-armed by the wake, while
/// the audio that triggered it is held by the pre-roll gate (armed by the same
/// `requestMonitorWake` call) and released once the fresh tap delivers. The
/// wake watchdog on the audio queue bounds that window, and `checkReadback`
/// skips every verdict outside `.awake`. The worst case is therefore one extra
/// stop/arm, never lost audio and never a no-hear verdict against a monitor
/// this function deliberately stopped.
func performMonitorSleep() {
    stateLock.lock()
    let mode = monitorSleeper.mode
    stateLock.unlock()
    guard mode == .sleeping else { return }
    // Invalidate the tap before stopping it: a callback that is already in
    // flight must not revive the delivery proof after this point.
    probeLock.lock()
    monitorArmGeneration &+= 1
    monitorEverDelivered = false
    lastMonitorTapAt = nil
    lastHeardAt = Date()
    loudRunStartAt = Date.distantPast
    probeLock.unlock()
    removeMonitorConfigObserver()
    if let monitor {
        monitor.stop()
        if monitorTapInstalled {
            monitor.inputNode.removeTap(onBus: 0)
        }
    }
    monitorTapInstalled = false
    // Deallocate the engine, not just stop it: CoreAudio keeps the process's
    // input-running attribution while an audio engine using the device is
    // alive, and the system microphone indicator stays lit until it is gone.
    monitor = nil
    monitorReady = false
    stateLock.lock()
    monitorBoundDeviceID = 0
    stateLock.unlock()
    noHearRestarts = 0
    noHearDeliveryWaitStartedAt = nil
    writeLog("[Bridge] monitor sleeping")
}

/// Arm the pre-roll gate for one sleep -> wake transition and start the
/// audio-side poll that releases it. Rebind, engine restart and watchdog
/// rebuilds never arm it, so a running session gains no extra latency.
func armPrerollGate(now: TimeInterval) {
    prerollGate.arm(now: now)
    prerollChunks.removeAll(keepingCapacity: true)
    startPrerollPolling()
}

/// Poll the wake on the audio queue: release the pre-roll gate as soon as the
/// new tap delivered or a gate limit is reached, and fuse the session when the
/// wake did not complete within its bounded timeout. Runs independently of the
/// main queue, so a busy main queue cannot leave arriving audio gated and
/// cannot hide a wake that never finishes.
func startPrerollPolling() {
    prerollTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(
        deadline: .now() + monitorPrerollPollSeconds,
        repeating: monitorPrerollPollSeconds,
        leeway: .milliseconds(5)
    )
    timer.setEventHandler {
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let timedOut = monitorSleeper.wakeTimedOut(now: now)
        if timedOut {
            monitorSleeper.finishWake(succeeded: false)
        }
        stateLock.unlock()
        if timedOut {
            writeLog("[Bridge] monitor wake timed out; sleep disabled for this helper")
            releasePreroll(nil, current: nil)
            return
        }
        guard prerollGate.isArmed else {
            // The gate can release long before the 2 s wake bound (the 300 ms
            // cap). Keep polling while the wake is still in flight; once it
            // resolved, this watchdog has nothing left to do.
            stateLock.lock()
            let stillWaking = monitorSleeper.mode == .waking
            stateLock.unlock()
            if !stillWaking {
                stopPrerollPolling()
            }
            return
        }
        let delivered = monitorTapHasDelivered()
        switch prerollGate.admit(bytes: 0, tapDelivered: delivered, now: now) {
        case .release(let cause):
            releasePreroll(cause, current: nil)
        case .hold, .pass:
            break
        }
    }
    timer.resume()
    prerollTimer = timer
}

func stopPrerollPolling() {
    prerollTimer?.cancel()
    prerollTimer = nil
}

/// Release the pre-roll gate through the normal schedule path — the same
/// resample/DSP/queue work as a live chunk — but only the newest audio inside
/// the release window. Older buffered audio is dropped with one summary line
/// instead of being handed to the closed-loop queue as one large burst.
/// Disarms first so the replayed chunks cannot re-enter the gate;
/// `prerollDraining` guards a re-entrant release.
func releasePreroll(_ cause: PrerollGate.Release?, current: Data?) {
    guard prerollGate.isArmed, !prerollDraining else { return }
    prerollDraining = true
    defer { prerollDraining = false }
    prerollGate.disarm()
    // The gate's 300 ms cap can pass before the wake itself resolved. While
    // the wake is still in flight the poll must stay alive: it owns the
    // bounded wake timeout, which would otherwise never be evaluated.
    stateLock.lock()
    let stillWaking = monitorSleeper.mode == .waking
    stateLock.unlock()
    if !stillWaking {
        stopPrerollPolling()
    }
    switch cause {
    case .timeout:
        writeLog("[Bridge] monitor pre-roll timeout; releasing buffered audio")
    case .cap:
        writeLog("[Bridge] monitor pre-roll cap reached; releasing buffered audio")
    case .tapDelivered, nil:
        break
    }
    let buffered = prerollChunks
    prerollChunks.removeAll(keepingCapacity: true)
    let plan = PrerollGate.releasePlan(
        bufferedBytes: buffered.map { $0.count },
        currentBytes: current?.count ?? 0
    )
    if plan.droppedBytes > 0 {
        let droppedMs = plan.droppedBytes / PrerollGate.pcmBytesPerMillisecond
        writeLog("[Bridge] monitor pre-roll dropped \(droppedMs)ms")
    }
    for chunk in buffered.suffix(plan.keepCount) {
        schedule(chunk)
    }
    if let current {
        schedule(current)
    }
}

/// End a running self-check window because real audio arrived (main queue).
/// The monitor is already running, so nothing has to be restarted; the state
/// machine left `.selfChecking` when the wake was requested.
func cancelIdleSelfCheck() {
    idleSelfCheckTimer?.cancel()
    idleSelfCheckTimer = nil
    stateLock.lock()
    idleSelfCheckPending = false
    stateLock.unlock()
}

/// Poll one self-check window on the main queue: delivery ends it early, and
/// the 1 s bound ends it without delivery.
func startIdleSelfCheckTimer() {
    idleSelfCheckTimer?.cancel()
    let startedAt = ProcessInfo.processInfo.systemUptime
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(
        deadline: .now() + monitorSelfCheckPollSeconds,
        repeating: monitorSelfCheckPollSeconds,
        leeway: .milliseconds(10)
    )
    timer.setEventHandler {
        stateLock.lock()
        let pending = idleSelfCheckPending
        let mode = monitorSleeper.mode
        // The event that opened this window can also start an engine restart
        // (the same hardware change reaches the output engine's own
        // observers), and the output engine can stop after the entry check
        // passed. Both are transient: a tap that never arrives then proves
        // nothing, so the window is abandoned instead of being turned into a
        // fuse that disables idle sleep for the rest of the process.
        let interrupted = engineUnavailable || restartPending || shuttingDown
        stateLock.unlock()
        guard pending, mode == .selfChecking else {
            idleSelfCheckTimer?.cancel()
            idleSelfCheckTimer = nil
            return
        }
        if interrupted || !engine.isRunning {
            idleSelfCheckTimer?.cancel()
            idleSelfCheckTimer = nil
            stateLock.lock()
            idleSelfCheckPending = false
            monitorSleeper.abortSelfCheck()
            stateLock.unlock()
            return
        }
        if monitorTapHasDelivered() {
            completeIdleSelfCheck(tapDelivered: true)
        } else if ProcessInfo.processInfo.systemUptime - startedAt
            >= monitorSelfCheckSeconds {
            completeIdleSelfCheck(tapDelivered: false)
        }
    }
    timer.resume()
    idleSelfCheckTimer = timer
}

/// End one self-check window (main queue). A delivered tap proves readback
/// works, so the monitor goes back to sleep while the stream is still idle;
/// no delivery fuses the session and the regular `monitor tap has not
/// delivered` / `monitor start failed` paths take over.
func completeIdleSelfCheck(tapDelivered: Bool) {
    idleSelfCheckTimer?.cancel()
    idleSelfCheckTimer = nil
    stateLock.lock()
    let sleepAgain = monitorSleeper.finishSelfCheck(
        tapDelivered: tapDelivered,
        now: ProcessInfo.processInfo.systemUptime,
        lastAudioAt: lastAudioAt
    )
    idleSelfCheckPending = false
    stateLock.unlock()
    if tapDelivered {
        writeLog("[Bridge] monitor idle self-check: readback ok")
    } else {
        writeLog("[Bridge] monitor idle self-check: no tap callback")
    }
    if sleepAgain {
        performMonitorSleep()
    }
}

/// One bounded self-check after a hardware/configuration event that arrived
/// while the monitor was asleep (main queue). Events may be lost, merged or
/// late, so this is a reinforcement: if it cannot prove readback, the regular
/// watchdog handles the recovery once audio resumes.
func handleIdleHardwareEvent() {
    stateLock.lock()
    let unavailable = engineUnavailable || restartPending || shuttingDown
    let now = ProcessInfo.processInfo.systemUptime
    // A tap callback only proves that the capture side is alive, so the output
    // engine is confirmed to be rendering before the monitor is armed: with a
    // stopped engine a silent tap would read as `readback ok`, and a start
    // that trips over a device reload would fuse idle sleep for this process.
    let engineRunning = engine.isRunning
    var started = false
    if !unavailable, shouldRunIdleSelfCheck(
        now: now,
        lastCheckAt: lastIdleSelfCheckAt,
        mode: monitorSleeper.mode,
        pending: idleSelfCheckPending,
        healthy: engineRunning
    ) {
        started = monitorSleeper.beginSelfCheck(now: now)
        if started {
            lastIdleSelfCheckAt = now
            idleSelfCheckPending = true
        }
    }
    stateLock.unlock()
    guard started else { return }
    // Keep the render watchdog in the loop on the audio queue.
    queue.async { checkRendering() }
    // Arm the monitor and wait for a fresh tap callback. A failed arm is
    // already reported by the existing `monitor start failed` marker and is
    // retried by the regular `monitor stopped -> restart` tick, so the window
    // ends without a readback verdict (and without fusing) instead of waiting
    // one second for a tap that cannot arrive.
    if startMonitor() {
        startIdleSelfCheckTimer()
    } else {
        stateLock.lock()
        idleSelfCheckPending = false
        monitorSleeper.abortSelfCheck()
        stateLock.unlock()
    }
}

/// Register the HAL listeners that feed `handleIdleHardwareEvent`. Called only
/// when the idle-sleep flag is set; the blocks stay in
/// `hardwareListenerBlocks` so CoreAudio never calls a released block.
func installHardwareEventListeners() {
    let selectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
    ]
    for selector in selectors {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handleIdleHardwareEvent()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            hardwareListenerBlocks.append(block)
        } else {
            writeLog("[Bridge] idle self-check listener failed: \(status)")
        }
    }
}

/// Merge any number of monitor configuration notifications into one delayed
/// rebind (main queue). The pending flag collapses a burst, the cooldown keeps
/// it from becoming a rebind loop, and the delayed block re-checks the engine
/// and the sleep state before touching the monitor.
func handleMonitorConfigurationChange() {
    let now = ProcessInfo.processInfo.systemUptime
    stateLock.lock()
    let engineHealthy = !(engineUnavailable || restartPending || shuttingDown)
    let accepted = shouldAcceptMonitorConfigChange(
        now: now,
        lastArmedAt: lastMonitorArmedAt,
        engineHealthy: engineHealthy,
        mode: monitorSleeper.mode,
        pending: monitorRebindPending
    )
    if accepted {
        monitorRebindPending = true
        lastMonitorArmedAt = now
    }
    stateLock.unlock()
    guard accepted else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + monitorConfigRebindDelay) {
        stateLock.lock()
        let drop = engineUnavailable || restartPending || shuttingDown
            || monitorSleeper.mode != .awake
        monitorRebindPending = false
        stateLock.unlock()
        if drop { return }
        rebindMonitor()
    }
}

func checkReadback() {
    stateLock.lock()
    let shuttingDownNow = shuttingDown
    let unavailable = engineUnavailable || restartPending
    let currentID = currentDeviceID
    let boundID = monitorBoundDeviceID
    stateLock.unlock()
    if shuttingDownNow { return }
    // While a restart is in flight (or the device is unavailable) the output
    // engine is deliberately not running; watchdog verdicts would be bogus.
    if unavailable { return }

    // Idle-sleep gate. It sits before the monitor-stopped restart so a
    // deliberately stopped monitor is not started again on the next tick, and
    // before any no-hear verdict so a sleeping monitor is never judged silent.
    let monitorRunning = monitor?.isRunning ?? false
    let monitorHealthy = monitorReady && monitorRunning
        && monitorTapHasDelivered()
    stateLock.lock()
    let sleeperEnabled = monitorSleeper.enabled
    let pendingFrames = pendingAudioFrames
    let sourceInstalled = inputSourceInstalled
    let startedSleep = sleeperEnabled && monitorSleeper.shouldSleep(
        now: ProcessInfo.processInfo.systemUptime,
        lastAudioAt: lastAudioAt,
        monitorHealthy: monitorHealthy,
        outputEngineRunning: engine.isRunning,
        pendingFrames: pendingFrames,
        inputConnected: sourceInstalled
    )
    let sleepMode = monitorSleeper.mode
    stateLock.unlock()
    if startedSleep {
        performMonitorSleep()
        return
    }
    if sleeperEnabled, sleepMode != .awake {
        // Sleeping, waking or self-checking: no restart and no no-hear verdict
        // applies until the monitor is armed again.
        return
    }

    if !monitorReady || !monitorRunning {
        writeLog("[Bridge] monitor stopped -> restart")
        startMonitor()
        return
    }

    let now = Date()
    probeLock.lock()
    let heardAt = lastHeardAt
    let loudOutAt = lastLoudOutAt
    let loudRunStart = loudRunStartAt
    let heardAgo = now.timeIntervalSince(heardAt)
    let everDelivered = monitorEverDelivered
    let tapAgo = lastMonitorTapAt.map { now.timeIntervalSince($0) }
    probeLock.unlock()

    if heardAgo < 0.5 {
        noHearRestarts = 0
        return
    }

    switch canArmNoHear(
        permission: microphonePermission(),
        monitorBound: boundID == currentID,
        everDelivered: everDelivered
    ) {
    case .permissionDenied:
        if !noHearPermissionDeniedLogged {
            noHearPermissionDeniedLogged = true
            writeLog("[Bridge] microphone permission denied; no-hear watchdog disabled")
        }
        return
    case .permissionUndetermined:
        if noHearPermissionWaitStartedAt == nil {
            noHearPermissionWaitStartedAt = now
        }
        let waited = now.timeIntervalSince(noHearPermissionWaitStartedAt!)
        if waited >= 10.0 {
            if !noHearPermissionDeniedLogged {
                noHearPermissionDeniedLogged = true
                writeLog("[Bridge] microphone permission still undetermined after 10s; no-hear watchdog disabled")
            }
            return
        }
        // Installing the tap is what surfaces the TCC prompt; retry every 2 s
        // for a bounded 10 s window before giving up on this process.
        if lastPermissionRetryAt == nil
            || now.timeIntervalSince(lastPermissionRetryAt!) >= 2.0 {
            lastPermissionRetryAt = now
            startMonitor()
        }
        return
    case .monitorNotBound, .waitingForTap:
        // Authorized but not yet delivering: either the monitor is waiting for
        // a rebind or the tap has not produced its first buffer. Waiting avoids
        // the sandbox false-positive; if the tap never delivers, rebuild it
        // once the grace window expires so the watchdog cannot stay inert.
        if noHearDeliveryWaitStartedAt == nil {
            noHearDeliveryWaitStartedAt = now
        }
        if now.timeIntervalSince(noHearDeliveryWaitStartedAt!) >= 10.0 {
            noHearDeliveryWaitStartedAt = now
            writeLog("[Bridge] monitor tap has not delivered; rebuilding monitor")
            rebindMonitor()
        }
        return
    case .allowed:
        noHearPermissionWaitStartedAt = nil
        noHearDeliveryWaitStartedAt = nil
        lastPermissionRetryAt = nil
        noHearPermissionDeniedLogged = false
    }

    let monitorTapStale: Bool
    if let tapAgo {
        monitorTapStale = tapAgo > 2.0
    } else {
        monitorTapStale = everDelivered
    }

    // We are actively sending loud audio but nothing comes back, or the tap
    // itself stopped delivering (the monitor is the wedged engine). Keep the
    // existing thresholds and the >=2 monitor rebuild path unchanged. The
    // predicate anchors the grace at the current loud run so the tap's ~85 ms
    // latency is not judged as device silence right after a quiet period.
    let outputSilent = noHearShouldFire(
        now: now,
        lastHeardAt: heardAt,
        lastLoudOutAt: loudOutAt,
        loudRunStartAt: loudRunStart
    )
    if outputSilent || monitorTapStale {
        noHearRestarts += 1
        if monitorTapStale && !outputSilent {
            writeLog("[Bridge] watchdog: monitor tap stale -> restart (no-hear #\(noHearRestarts))")
        } else {
            writeLog("[Bridge] watchdog: output silent at device -> restart (no-hear #\(noHearRestarts))")
        }
        if noHearRestarts >= 2 {
            // Restarting the output did not help; the monitor engine itself
            // may be the wedged one.
            noHearRestarts = 0
            rebindMonitor()
        }
        _ = requestRestart()
    }
}

// AVAudioEngine stops itself when the audio device configuration changes
// (default input switch, aggregate device, sample-rate change). Without
// restarting it, the player accepts buffers but never renders -> silence.
func handleConfigurationChange() {
    stateLock.lock()
    if shuttingDown {
        stateLock.unlock()
        return
    }
    let alreadyPending = restartPending
    if alreadyPending {
        restartAgain = true
        if loggedRestartAgain {
            stateLock.unlock()
            return
        }
        loggedRestartAgain = true
    }
    stateLock.unlock()

    if alreadyPending {
        writeLog("[Bridge] configuration change during restart -> one more restart queued")
        return
    }
    // Log the documented soak marker only when a restart was actually
    // accepted; during a backoff the retry policy already owns recovery.
    if requestRestart() {
        writeLog("[Bridge] configuration change -> restarting engine")
    }
}

NotificationCenter.default.addObserver(
    forName: .AVAudioEngineConfigurationChange,
    object: engine,
    queue: .main
) { _ in
    handleConfigurationChange()
}

func schedule(_ chunk: Data) {
    stateLock.lock()
    let chunkUptime = ProcessInfo.processInfo.systemUptime
    // Every arriving block counts as activity, including the blocks this call
    // buffers or drops: a resumed stream must never look idle.
    lastAudioAt = chunkUptime
    let unavailable = engineUnavailable || shuttingDown
    stateLock.unlock()
    if unavailable {
        // The retry policy owns recovery. Dropping the chunk here keeps
        // scheduledTotal at zero while the engine is down, so the queue
        // controller cannot invent a backlog and add a second restart path.
        _ = requestRestart()
        return
    }
    if !engine.isRunning {
        _ = requestRestart(reason: "engine stopped")
        return
    }

    // A PCM block is the main wake trigger: a sleeping monitor can only be
    // woken by the stream that follows the idle period, and this is the one
    // path every block takes. The pre-roll gate then holds the first chunks
    // until the fresh tap has delivered (or a bound is reached), so the
    // opening of a phrase is not lost while the monitor arms.
    if options.monitorIdleSleep, !prerollDraining {
        if requestMonitorWake() {
            armPrerollGate(now: chunkUptime)
        }
        switch prerollGate.admit(
            bytes: chunk.count,
            tapDelivered: monitorTapHasDelivered(),
            now: chunkUptime
        ) {
        case .hold:
            prerollChunks.append(chunk)
            return
        case .release(let cause):
            releasePreroll(cause, current: chunk)
            return
        case .pass:
            break
        }
    }

    let now = Date()
    // After a pause longer than any buffered audio, the tail still sitting in
    // the player is stale. Drop it and start from the live edge; re-anchoring
    // only the statistics would keep that tail as permanent latency.
    //
    // Order matters: this block must stay BEFORE the resample/DSP pass so the
    // first block after the pause is rendered with cleared state — resampler
    // step back to 1.0, empty 2 ms lookahead / AGC / gate / limiter. Resetting
    // only after process() would ship that block through the stale filters and
    // then throw the state away. Keep the body aligned with the engine-restart
    // path (noteRestartSuccess / resampler.reset / processor.reset /
    // bufferTracker.restartSucceeded); only the stop() + stale-tail drop
    // differs. resetQueueAccounting still runs before scheduleBuffer.
    if let last = lastScheduleAt, now.timeIntervalSince(last) > 2.0 {
        player.stop()
        player.play()
        resetQueueAccounting()
        lastRenderedSample = -1
        lastScheduleAt = nil
        queueDecision.noteRestartSuccess()
        resampler.reset()
        processor.reset()
        bufferLock.lock()
        bufferTracker.restartSucceeded()
        bufferLock.unlock()
    }

    // The queue controller changes `step` once per second; resample before the
    // DSP so the processor always sees a nominal 48 kHz stream.
    let pcm = processor.process(resampler.process(chunk, step: resampler.step))
    let frames = AVAudioFrameCount(pcm.count / 2)
    guard frames > 0 else { return }
    // Reuse a pooled buffer when one is big enough; otherwise allocate one at
    // a power-of-two capacity so small chunks stop allocating every time.
    let capacity = bufferPoolCapacityFrames(Int(frames))
    bufferLock.lock()
    let pooledBuffer = audioBufferPool.take(where: { $0.frameCapacity >= capacity })
    bufferLock.unlock()
    guard let buf = pooledBuffer
        ?? AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: capacity) else {
        return
    }
    buf.frameLength = frames
    var outgoingLoud = false
    pcm.withUnsafeBytes { raw in
        if let dst = buf.int16ChannelData?[0], let src = raw.baseAddress {
            memcpy(dst, src, pcm.count)
            let samples = src.assumingMemoryBound(to: Int16.self)
            for i in 0..<(pcm.count / 2) where abs(Int(samples[i])) > Int(outgoingThreshold) {
                outgoingLoud = true
                break
            }
        }
    }
    if outgoingLoud {
        let loudAt = Date()
        probeLock.lock()
        // A new loud run after a pause gets a fresh readback grace: the monitor
        // tap buffers 4096 frames (~85 ms), so it cannot have heard audio that
        // started less than one buffer ago. Without this re-anchor, a tone that
        // began seconds after the monitor was armed was judged against the arm
        // time and restarted a healthy engine ~100 ms after the tone started.
        if loudAt.timeIntervalSince(lastLoudOutAt) > noHearLoudWindowSeconds {
            loudRunStartAt = loudAt
        }
        lastLoudOutAt = loudAt
        probeLock.unlock()
    }

    // First buffer of a session: start the player and anchor the queue
    // counters at zero so no idle render time is counted as delivered audio.
    if !player.isPlaying {
        player.play()
        resetQueueAccounting()
        lastRenderedSample = -1
    }

    lastScheduleAt = now
    scheduleCount += 1
    let count = scheduleCount
    // Sample the player timeline at the scheduling instant so the old
    // scheduled interval settles before this buffer's frames join the queue.
    let schedulingSampleTime = currentPlayerSampleTime()

    bufferLock.lock()
    let generation = bufferTracker.schedule()
    bufferLock.unlock()
    player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { _ in
        bufferLock.lock()
        bufferTracker.complete(generation)
        audioBufferPool.give(buf)
        bufferLock.unlock()
    }
    queueAccounting.schedule(frames: Int64(frames), sampleTime: schedulingSampleTime)
    if options.monitorIdleSleep {
        stateLock.lock()
        pendingAudioFrames = queueAccounting.pendingFrames
        stateLock.unlock()
    }
    if count % 100 == 0 {
        checkRendering()
    }
}

let stdin = FileHandle.standardInput
var oddByte = Data()

/// Feeds raw bytes into the scheduler, keeping PCM16 sample alignment across
/// reads and across TCP/stdin chunk boundaries.
func feed(_ data: Data) {
    var bytes = data
    if !oddByte.isEmpty {
        bytes = oddByte + bytes
        oddByte = Data()
    }
    if bytes.count % 2 == 1 {
        oddByte = bytes.suffix(1)
        bytes = bytes.dropLast()
    }
    if !bytes.isEmpty {
        // `bytes` is already a Data (`dropLast()` keeps the type); passing it
        // directly avoids a second copy of the read buffer.
        schedule(bytes)
    }
}

func connectTCP(host: String, port: UInt16) -> Int32? {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else {
        return nil
    }
    defer { freeaddrinfo(result) }
    var candidate: UnsafeMutablePointer<addrinfo>? = first
    while let ai = candidate {
        let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
        if fd >= 0 {
            if connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 {
                return fd
            }
            close(fd)
        }
        candidate = ai.pointee.ai_next
    }
    return nil
}

// Input is read with dispatch sources rather than a blocking read loop: the
// blocking loop used to occupy the serial queue forever, so timers could not
// run queue-control work. The handlers below stay short and hand data to
// feed()/schedule() on the same queue.
var readSource: DispatchSourceRead?
var inputPollTimer: DispatchSourceTimer?
var finishing = false

func readFromFD(_ fd: Int32, maxBytes: Int = 16384) -> (bytes: Int, error: Int32) {
    var buffer = [UInt8](repeating: 0, count: max(1, maxBytes))
    let n = buffer.withUnsafeMutableBytes {
        Darwin.read(fd, $0.baseAddress, $0.count)
    }
    // Capture errno before feed() can clobber it.
    let readError = errno
    if n > 0 {
        feed(Data(buffer[0..<n]))
    }
    return (n, readError)
}

/// FIONREAD is not exposed to Swift by the macOS SDK; this is its value from
/// <sys/ioctl.h>.
private let fionreadRequest: UInt = 0x4004667f

func availableBytes(_ fd: Int32) -> Int {
    var count: Int32 = 0
    guard ioctl(fd, fionreadRequest, &count) == 0, count > 0 else { return 0 }
    return Int(count)
}

/// Poll the input descriptor for HUP independently of the read source. A FIFO
/// writer can close while bytes are still buffered; drain POLLIN first, then
/// cancel the read source so its cancel handler (already on this queue) runs
/// finishAfterDrain without a main-queue deadlock.
func pollInput(_ fd: Int32) {
    var descriptor = pollfd()
    descriptor.fd = fd
    descriptor.events = Int16(POLLIN)
    descriptor.revents = 0
    let ready = poll(&descriptor, 1, 0)
    guard ready > 0 else { return }

    if (descriptor.revents & Int16(POLLIN)) != 0 {
        // Read only bytes the kernel says are available, so a blocking
        // descriptor cannot stall the audio queue. The cap keeps one timer
        // tick from monopolising the queue on a very large pipe buffer.
        var drained = 0
        while drained < 65536 {
            let available = availableBytes(fd)
            if available <= 0 { break }
            let wanted = min(available, 16384)
            let result = readFromFD(fd, maxBytes: wanted)
            if result.bytes > 0 {
                drained += result.bytes
                if result.bytes < wanted { break }
                continue
            }
            if result.bytes == 0
                || (result.error != EAGAIN && result.error != EINTR) {
                readSource?.cancel()
                return
            }
            break
        }
    }
    if (descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
        readSource?.cancel()
    }
}

func installInputPollTimer(fd: Int32) {
    inputPollTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
    timer.setEventHandler {
        stateLock.lock()
        let stop = shuttingDown
        stateLock.unlock()
        if stop { return }
        pollInput(fd)
    }
    timer.resume()
    inputPollTimer = timer
}

func finishAfterDrain() {
    // The drain/teardown must run on the audio queue, where the rest of the
    // engine state lives. The cancel handler already runs there; this guard is
    // for any other caller.
    if DispatchQueue.getSpecific(key: queueKey) == nil {
        queue.async { finishAfterDrain() }
        return
    }
    if finishing { return }
    finishing = true

    stateLock.lock()
    shuttingDown = true
    stateLock.unlock()

    pendingRestartWork?.cancel()
    pendingRestartWork = nil
    inputPollTimer?.cancel()
    inputPollTimer = nil

    // Let already-scheduled audio drain (capped so a closed app exits promptly).
    Thread.sleep(forTimeInterval: 2.5)
    player.stop()
    engine.stop()
    // monitorReady/tap state is owned by the main queue; checkReadback also
    // returns immediately once shuttingDown is set.
    DispatchQueue.main.sync {
        removeMonitorConfigObserver()
        monitor?.stop()
        if monitorTapInstalled {
            monitor?.inputNode.removeTap(onBus: 0)
            monitorTapInstalled = false
        }
        monitor = nil
    }
    // The last diagnostics (queue/watchdog lines) must reach stderr before the
    // process leaves; the writer is asynchronous by design.
    flushLogs()
    exit(0)
}

func installReadSource(fd: Int32) {
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler {
        let result = readFromFD(fd)
        if result.bytes == 0
            || (result.bytes < 0 && result.error != EAGAIN && result.error != EINTR) {
            source.cancel()
        }
    }
    source.setCancelHandler {
        inputPollTimer?.cancel()
        inputPollTimer = nil
        stateLock.lock()
        inputSourceInstalled = false
        stateLock.unlock()
        if fd != FileHandle.standardInput.fileDescriptor {
            close(fd)
        }
        finishAfterDrain()
    }
    readSource = source
    source.resume()
    stateLock.lock()
    inputSourceInstalled = true
    stateLock.unlock()
    // The input source exists now, which is what makes an idle monitor
    // eligible for sleep; a monitor that already slept during startup comes
    // back here (this trigger runs once per process).
    _ = requestMonitorWake()
    installInputPollTimer(fd: fd)
}

// TCP connect retries belong on their own queue: the old code slept up to two
// minutes inside the audio queue, which froze queue control and the readback
// watchdog for the entire retry window.
let connectQueue = DispatchQueue(label: "pcm2blackhole.connect")
if let spec = tcpSpec, let endpoint = tcpEndpoint {
    connectQueue.async {
        // The app may still be starting; retry for up to two minutes.
        var fd: Int32 = -1
        var attempts = 0
        while fd < 0 && attempts < 240 {
            stateLock.lock()
            let stop = shuttingDown
            stateLock.unlock()
            if stop { return }
            fd = connectTCP(host: endpoint.host, port: endpoint.port) ?? -1
            if fd < 0 {
                attempts += 1
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        guard fd >= 0 else {
            writeLog("[Bridge] could not connect to \(spec)")
            flushLogs()
            exit(1)
        }
        writeLog("[Bridge] connected to \(spec)")
        queue.async {
            stateLock.lock()
            let stop = shuttingDown
            stateLock.unlock()
            if stop {
                close(fd)
                return
            }
            installReadSource(fd: fd)
        }
    }
} else {
    queue.async {
        installReadSource(fd: stdin.fileDescriptor)
    }
}

// Readback verdict once per second. This catches the wedge that render-time
// checks cannot see: the engine keeps rendering but the device stays silent.
startMonitor()

// The idle-sleep feature is the only consumer of the monitor configuration
// observer (registered by startMonitor for each engine) and the HAL listeners:
// with the flag off, the default path registers nothing and keeps its exact
// previous behaviour.
if options.monitorIdleSleep {
    installHardwareEventListeners()
}

// Watch the profile file so switching scenes does not restart the bridge and
// does not interrupt audio. The processor applies the change at a chunk
// boundary. The watcher is kept in a global so its timers and event source
// outlive the startup block.
if let path = profileFile {
    let watcher = ProfileFileWatcher(
        path: path,
        initial: initialProfile
    ) { next in
        processor.setProfile(next)
        writeLog("[Bridge] audio profile=\(next.rawValue) (live)")
    }
    profileWatcher = watcher
    watcher.start()
}

// ---------------------------------------------------------------------------
// Queue controller: runs on the IO queue, so it sees the same state as
// schedule(). Keeping the player queue at a small constant value is what keeps
// the virtual microphone in real time; the old wall-clock "backlog" number
// could not see audio already sitting in the player.
// ---------------------------------------------------------------------------
func currentPlayerSampleTime() -> Int64? {
    guard let nodeTime = player.lastRenderTime,
          let playerTime = player.playerTime(forNodeTime: nodeTime) else { return nil }
    return Int64(playerTime.sampleTime)
}

func updateRenderedTotal() {
    guard let sampleTime = currentPlayerSampleTime() else { return }
    queueAccounting.observe(sampleTime: sampleTime)
}

func enforceQueueBound() {
    stateLock.lock()
    let unavailable = engineUnavailable || shuttingDown
    stateLock.unlock()
    if unavailable { return }

    updateRenderedTotal()
    let queueMs = Double(queueAccounting.pendingFrames) / 48.0
    let now = Date()
    let uptimeNow = ProcessInfo.processInfo.systemUptime
    // Mirror the real backlog for the sleep gate and the watchdog, and use the
    // same 1 Hz tick as a bounded wake fallback: audio that is still queued
    // while the state machine believes the stream is idle must wake the
    // monitor even if the chunk that queued it arrived while it was awake.
    stateLock.lock()
    pendingAudioFrames = queueAccounting.pendingFrames
    let pendingFrames = pendingAudioFrames
    let sleepMode = monitorSleeper.mode
    let lastAudio = lastAudioAt
    stateLock.unlock()
    if options.monitorIdleSleep, sleepMode == .sleeping, pendingFrames > 0 {
        _ = requestMonitorWake()
    }
    if now.timeIntervalSince(lastQueueLogAt) >= 5.0,
       shouldLogQueueLine(
           idleSeconds: uptimeNow - lastAudio,
           queueMs: queueMs
       ) {
        lastQueueLogAt = now
        writeLog("[Bridge] queue=\(Int(queueMs))ms")
    }

    bufferLock.lock()
    let outstandingDropped = bufferTracker.hasOutstandingDropped()
    bufferLock.unlock()

    let verdict = queueDecision.evaluate(
        now: now,
        queueMs: queueMs,
        dropStillOutstanding: outstandingDropped
    )

    switch verdict.action {
    case .drop:
        if verdict.verified {
            bufferLock.lock()
            bufferTracker.clearDroppedMarker()
            bufferLock.unlock()
        }
        // A backlog over ~0.3 s is already stale audio, and draining it by
        // resampling would take minutes. Jump to the live edge instead: the
        // user loses that (old) audio once, rather than hearing every later
        // sample late.
        bufferLock.lock()
        let droppedGeneration = bufferTracker.drop()
        bufferLock.unlock()
        writeLog(
            "[Bridge] queue \(Int(queueMs))ms -> drop stale backlog "
                + "(generation \(droppedGeneration))"
        )
        player.stop()
        player.play()
        resetQueueAccounting()
        lastRenderedSample = -1
        resampler.reset()

    case .restart:
        // If stop()/play() did not release the queue (or the old generation's
        // buffers never completed), escalate to a full engine restart, which
        // definitely resets the player's timeline.
        writeLog("[Bridge] queue still \(Int(queueMs))ms after drop -> restart engine")
        _ = requestRestart()

    case .none:
        if verdict.verified {
            bufferLock.lock()
            bufferTracker.clearDroppedMarker()
            bufferLock.unlock()
        }
    }

    // Proportional drift correction. 63 ppm (measured device vs Mac clock) needs
    // a step of 1.000063; a 250 ms error asks for at most ±0.375 %, clamped by
    // DriftResampler to ±2 %. Speech tolerates this without audible artifacts.
    let error = min(250.0, max(-250.0, queueMs - queueTargetMs))
    resampler.step = 1.0 + error * 1.5e-5
}

Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
    queue.async { enforceQueueBound() }
}

Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
    checkReadback()
}

RunLoop.main.run()
