import Foundation
import AVFoundation
import CoreAudio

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

    if selfTestFailures == 0 {
        print("SELF-TEST PASS")
        return true
    }
    print("SELF-TEST FAIL (\(selfTestFailures) failures)")
    return false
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
}

func parseTCP(_ spec: String) -> (host: String, port: UInt16)? {
    let parts = spec.split(separator: ":")
    guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
    return (String(parts[0]), port)
}

func cliError(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("[Bridge] \(message)\n").utf8))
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
    FileHandle.standardError.write(("device not found: \(targetName)\n").data(using: .utf8)!)
    if audioDeviceNameExists(targetName) {
        let message = "[Bridge] a device named \"\(targetName)\" exists but was not found under plug-in "
            + "\(BridgeOptions.defaultPluginBundleID); a legacy or unrelated driver may own that name.\n"
        FileHandle.standardError.write(message.data(using: .utf8)!)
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
    FileHandle.standardError.write(("setDeviceID failed: \(error)\n").data(using: .utf8)!)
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
    FileHandle.standardError.write(("engine start failed: \(error)\n").data(using: .utf8)!)
    exit(1)
}
// Do not start the player yet: its sample time advances while playing even
// with nothing scheduled, which would make the queue counter read negative.
// The first schedule() starts it and anchors the counters at zero.
FileHandle.standardError.write(
    "pcm2blackhole ready: \(targetName) id=\(deviceID) out=\(outputFormat.sampleRate)Hz/\(outputFormat.channelCount)ch\n"
        .data(using: .utf8)!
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
let queueTargetMs: Double = QueueDecision.targetMs
var scheduledTotal: Int64 = 0
var renderedTotal: Int64 = 0
var lastPlayerSampleTime: AVAudioFramePosition = 0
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

func writeLog(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

/// Re-anchor the queue counters after the player's timeline restarted. Calling
/// player.stop() discards every scheduled buffer *and* resets playerTime to
/// zero; without resetting lastPlayerSampleTime the render counter would stop
/// advancing forever and every later check would see the same phantom backlog.
func resetQueueAccounting() {
    scheduledTotal = 0
    renderedTotal = 0
    lastPlayerSampleTime = 0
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
let processor = AudioProcessor(profile: initialProfile)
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
            + "domain=\(failure.error.domain) code=\(failure.error.code))"
    )

    if shouldExit {
        writeLog("[Bridge] engine restart failed \(failures) times; exiting")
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
    // health can return to 正常 instead of waiting for the next exit.
    writeLog("[Bridge] engine restart succeeded")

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
let monitor = AVAudioEngine()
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

func startMonitor() {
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
    do {
        // Re-setting the device on a running engine is unnecessary and can
        // briefly disturb the capture stream; only do it when (re)starting.
        if !wasRunning {
            try monitor.inputNode.auAudioUnit.setDeviceID(deviceID)
        }
        let mf = monitor.inputNode.inputFormat(forBus: 0)
        if !monitorTapInstalled {
            monitor.inputNode.installTap(onBus: 0, bufferSize: 4096, format: mf) { buf, _ in
                // Record delivery before the channel-data guard: even a silent
                // (all-zero) buffer proves the tap itself is alive, which is
                // exactly what the no-hear gate needs to distinguish a sandbox
                // muted monitor from a silent device.
                probeLock.lock()
                lastMonitorTapAt = Date()
                monitorEverDelivered = true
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
        }
        if !monitor.isRunning {
            try monitor.start()
        }
        monitorReady = true
        stateLock.lock()
        monitorBoundDeviceID = deviceID
        stateLock.unlock()
        if !wasRunning {
            probeLock.lock()
            lastHeardAt = Date()
            probeLock.unlock()
            writeLog("[Bridge] monitor listening on \(targetName) \(mf.sampleRate)Hz/\(mf.channelCount)ch")
        }
    } catch {
        monitorReady = false
        writeLog("[Bridge] monitor start failed: \(error)")
    }
}

/// Rebuild the monitor against the current device id. Must run on the main
/// queue (the only place that owns monitorReady/tap installation).
func rebindMonitor() {
    monitor.stop()
    if monitorTapInstalled {
        monitor.inputNode.removeTap(onBus: 0)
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

    if !monitorReady || !monitor.isRunning {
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
    guard frames > 0,
          let buf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frames) else { return }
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

    bufferLock.lock()
    let generation = bufferTracker.schedule()
    bufferLock.unlock()
    player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { _ in
        bufferLock.lock()
        bufferTracker.complete(generation)
        bufferLock.unlock()
    }
    scheduledTotal += Int64(frames)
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
        schedule(Data(bytes))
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
        monitor.stop()
    }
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
        if fd != FileHandle.standardInput.fileDescriptor {
            close(fd)
        }
        finishAfterDrain()
    }
    readSource = source
    source.resume()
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

// Poll the profile file so switching scenes does not restart the bridge and
// does not interrupt audio. The processor applies the change at a chunk
// boundary.
if let path = profileFile {
    var lastProfile = initialProfile.rawValue
    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
        guard let next = readProfileFile(path),
              next.rawValue != lastProfile else { return }
        lastProfile = next.rawValue
        processor.setProfile(next)
        writeLog("[Bridge] audio profile=\(next.rawValue) (live)")
    }
}

// ---------------------------------------------------------------------------
// Queue controller: runs on the IO queue, so it sees the same state as
// schedule(). Keeping the player queue at a small constant value is what keeps
// the virtual microphone in real time; the old wall-clock "backlog" number
// could not see audio already sitting in the player.
// ---------------------------------------------------------------------------
func updateRenderedTotal() {
    guard let nodeTime = player.lastRenderTime,
          let playerTime = player.playerTime(forNodeTime: nodeTime) else { return }
    let sampleTime = playerTime.sampleTime
    if sampleTime >= lastPlayerSampleTime {
        // The player timeline also advances while it has nothing scheduled
        // (silence after a pause). Only frames that were actually scheduled
        // count as rendered; clamping here keeps the queue from going
        // negative and prevents a short pause from inventing "credit" that
        // would later be mistaken for a drained queue.
        let delta = Int64(sampleTime - lastPlayerSampleTime)
        renderedTotal = min(scheduledTotal, renderedTotal + delta)
        lastPlayerSampleTime = sampleTime
    } else {
        // The player timeline restarted behind our back. Re-anchor instead of
        // freezing; the explicit stop paths already reset both totals.
        lastPlayerSampleTime = sampleTime
    }
}

func enforceQueueBound() {
    stateLock.lock()
    let unavailable = engineUnavailable || shuttingDown
    stateLock.unlock()
    if unavailable { return }

    updateRenderedTotal()
    let queueMs = Double(scheduledTotal - renderedTotal) / 48.0
    let now = Date()
    if now.timeIntervalSince(lastQueueLogAt) >= 5.0 {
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
