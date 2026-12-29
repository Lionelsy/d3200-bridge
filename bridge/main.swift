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
    let initialPpid = getppid()
    var warnedEPERM = false
    timer.schedule(
        deadline: .now() + 2.0,
        repeating: 2.0,
        leeway: .milliseconds(250)
    )
    timer.setEventHandler {
        let currentPpid = getppid()
        if initialPpid == parentPid && currentPpid != parentPid {
            let message = "[Bridge] parent \(parentPid) gone; exiting\n"
            _ = message.withCString { write(STDERR_FILENO, $0, strlen($0)) }
            _exit(0)
        }
        errno = 0
        let alive = kill(parentPid, 0)
        // Read errno before any other call can clobber it.
        let checkErrno = errno
        switch evaluateParentWatchdog(
            parentPid: parentPid,
            initialPpid: initialPpid,
            currentPpid: currentPpid,
            killResult: alive,
            killErrno: checkErrno
        ) {
        case .alive:
            return
        case .warnEperm:
            // Permission denied does not mean "gone". When monitoring a PID
            // other than our direct parent under the app sandbox, kill() may
            // be permanently denied; say so once so the log cannot be mistaken
            // for a working guard.
            if !warnedEPERM {
                warnedEPERM = true
                let message = "[Bridge] parent check EPERM; treating as alive "
                    + "(watchdog may be inert under sandbox)\n"
                _ = message.withCString { write(STDERR_FILENO, $0, strlen($0)) }
            }
        case .exit:
            // Best-effort stderr write, then leave immediately: the parent is
            // gone, so draining or stopping CoreAudio here only delays exit.
            let message = "[Bridge] parent \(parentPid) gone; exiting\n"
            _ = message.withCString { write(STDERR_FILENO, $0, strlen($0)) }
            _exit(0)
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
/// Timestamp of the last genuine audible readback from the monitor tap
/// (`peak > probeThreshold`). Only this timestamp may reset `noHearRestarts`.
var lastRealHeardAt = Date.distantPast
/// Non-audible grace anchor refreshed when the output graph restarts or the
/// monitor starts/rebinds/sleeps. Feeds `noHearShouldFire`, never the
/// `noHearRestarts` reset gate.
var lastRestartGraceAt = Date.distantPast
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
    // Refresh only `lastRestartGraceAt`, never `lastRealHeardAt`, so a wedged
    // monitor still reaches `noHearRestarts >= 2` and triggers `rebindMonitor()`.
    probeLock.lock()
    lastRestartGraceAt = Date()
    lastLoudOutAt = Date.distantPast
    loudRunStartAt = Date.distantPast
    noHearPulseTracker.reset()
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
/// Missed-pulse accumulator for intermittent short utterances that never keep
/// the continuous no-hear predicate alive. Every access holds `probeLock`.
var noHearPulseTracker = NoHearPulseTracker()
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
                lastRealHeardAt = Date()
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
            lastRestartGraceAt = Date()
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
    lastRestartGraceAt = Date()
    loudRunStartAt = Date.distantPast
    noHearPulseTracker.reset()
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
    lastRestartGraceAt = Date()
    loudRunStartAt = Date.distantPast
    noHearPulseTracker.reset()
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
        // Reset so missed pulses accumulated before sleep never carry over.
        probeLock.lock()
        noHearPulseTracker.reset()
        probeLock.unlock()
        return
    }

    if !monitorReady || !monitorRunning {
        writeLog("[Bridge] monitor stopped -> restart")
        startMonitor()
        return
    }

    let now = Date()
    probeLock.lock()
    let realHeardAt = lastRealHeardAt
    let restartGraceAt = lastRestartGraceAt
    let loudOutAt = lastLoudOutAt
    let loudRunStart = loudRunStartAt
    let everDelivered = monitorEverDelivered
    let tapAgo = lastMonitorTapAt.map { now.timeIntervalSince($0) }
    probeLock.unlock()

    if noHearShouldResetRestarts(now: now, lastRealHeardAt: realHeardAt) {
        probeLock.lock()
        noHearPulseTracker.reset()
        probeLock.unlock()
        noHearRestarts = 0
        return
    }

    switch canArmNoHear(
        permission: microphonePermission(),
        monitorBound: boundID == currentID,
        everDelivered: everDelivered
    ) {
    case .permissionDenied:
        probeLock.lock()
        noHearPulseTracker.reset()
        probeLock.unlock()
        if !noHearPermissionDeniedLogged {
            noHearPermissionDeniedLogged = true
            writeLog("[Bridge] microphone permission denied; no-hear watchdog disabled")
        }
        return
    case .permissionUndetermined:
        probeLock.lock()
        noHearPulseTracker.reset()
        probeLock.unlock()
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
        probeLock.lock()
        noHearPulseTracker.reset()
        probeLock.unlock()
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
        lastHeardAt: noHearEffectiveHeardAt(
            lastRealHeardAt: realHeardAt,
            lastRestartGraceAt: restartGraceAt
        ),
        lastLoudOutAt: loudOutAt,
        loudRunStartAt: loudRunStart
    )
    probeLock.lock()
    let trackerFired = noHearPulseTracker.observe(
        now: now,
        loudRunStartAt: loudRunStartAt,
        lastLoudOutAt: lastLoudOutAt,
        lastRealHeardAt: lastRealHeardAt
    )
    probeLock.unlock()
    if outputSilent || monitorTapStale || trackerFired {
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

/// Marks a file descriptor non-blocking so `Darwin.read()` on `pcm2blackhole.input`
/// returns `EAGAIN`/`EWOULDBLOCK` instead of deadlocking the serial audio queue
/// if `pollInput()` drained the socket ahead of a queued `DispatchSourceRead`.
@discardableResult
func setNonBlocking(_ fd: Int32) -> Bool {
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0 else { return false }
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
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
                if setNonBlocking(fd) {
                    return fd
                }
                close(fd)
                candidate = ai.pointee.ai_next
                continue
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
                || (result.error != EAGAIN && result.error != EWOULDBLOCK && result.error != EINTR) {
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
    if fd != FileHandle.standardInput.fileDescriptor {
        _ = setNonBlocking(fd)
    }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler {
        let result = readFromFD(fd)
        if result.bytes == 0
            || (result.bytes < 0 && result.error != EAGAIN && result.error != EWOULDBLOCK && result.error != EINTR) {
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
