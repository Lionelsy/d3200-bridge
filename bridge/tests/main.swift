import Foundation

// Offline probe for AudioProcessor (and optionally DriftResampler). Not
// shipped in the app bundle and never touches a CoreAudio device.
//
// Default build: AudioProcessor only. Keep every unconditional symbol in this
// file limited to AudioProcessor so this source set keeps compiling:
//
//   probe_dir="$(mktemp -d)"
//   swiftc -O -swift-version 5 bridge/AudioProcessor.swift \
//     bridge/tests/main.swift -o "$probe_dir/dsp_probe"
//   "$probe_dir/dsp_probe" --selftest
//   "$probe_dir/dsp_probe" --profile far --in speech.raw --out speech-far.raw
//
// Full build: also link DriftResampler.swift and opt in with
// -D DSP_PROBE_WITH_RESAMPLER to run the resampler carry/alignment checks:
//
//   probe_dir="$(mktemp -d)"
//   swiftc -O -swift-version 5 -D DSP_PROBE_WITH_RESAMPLER \
//     bridge/AudioProcessor.swift bridge/DriftResampler.swift \
//     bridge/tests/main.swift -o "$probe_dir/dsp_probe"
//   "$probe_dir/dsp_probe" --selftest
//   "$probe_dir/dsp_probe" --profile far --switch 1.2:close \
//     --in speech.raw --out speech-far-then-close.raw
//
// --selftest runs the DSP fast-gate, gain-ramp, reset and passthrough checks;
// the odd-carry check also exercises DriftResampler, but only in the opt-in
// build.

let sampleRate = 48000.0

func metrics(_ data: Data) -> (rms: Double, peak: Double, clip: Int, maxJump: Int) {
    let count = data.count / 2
    guard count > 0 else { return (-999, -999, 0, 0) }
    var sum = 0.0
    var peak = 0
    var clip = 0
    var maxJump = 0
    var previous: Int16 = 0
    data.withUnsafeBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in 0..<count {
            let v = Int(samples[i])
            sum += Double(v) * Double(v)
            let magnitude = abs(v)
            if magnitude > peak { peak = magnitude }
            if magnitude >= 32760 { clip += 1 }
            if i > 0 {
                let jump = abs(v - Int(previous))
                if jump > maxJump { maxJump = jump }
            }
            previous = samples[i]
        }
    }
    let rms = sqrt(sum / Double(count))
    func db(_ value: Double) -> Double {
        value > 0 ? 20 * log10(value / 32768.0) : -999
    }
    return (db(rms), db(Double(peak)), clip, maxJump)
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("dsp_probe: \(message)\n".utf8))
    exit(code)
}

// MARK: - Synthetic signal helpers (all 48 kHz mono PCM16)

func toneSamples(seconds: Double, hz: Double, amplitude: Double) -> [Int16] {
    let count = Int((seconds * sampleRate).rounded())
    var out = [Int16](repeating: 0, count: count)
    for i in 0..<count {
        let value = amplitude * 32767.0
            * sin(2.0 * Double.pi * hz * Double(i) / sampleRate)
        out[i] = Int16(max(-32768, min(32767, value.rounded())))
    }
    return out
}

func noiseSamples(seconds: Double, amplitude: Int, seed: inout UInt32) -> [Int16] {
    let count = Int((seconds * sampleRate).rounded())
    let span = UInt32(2 * amplitude + 1)
    var out = [Int16](repeating: 0, count: count)
    for i in 0..<count {
        seed = seed &* 1664525 &+ 1013904223
        let value = Int((seed >> 16) % span) - amplitude
        out[i] = Int16(value)
    }
    return out
}

func pcmData(_ samples: [Int16]) -> Data {
    samples.withUnsafeBufferPointer { Data(buffer: $0) }
}

func toInt16(_ data: Data) -> [Int16] {
    let count = data.count / 2
    guard count > 0 else { return [] }
    return data.withUnsafeBytes { raw -> [Int16] in
        Array(raw.bindMemory(to: Int16.self))
    }
}

func runChunked(
    _ processor: AudioProcessor,
    _ samples: [Int16],
    chunkFrames: Int = 960
) -> [Int16] {
    var output: [Int16] = []
    output.reserveCapacity(samples.count + 8)
    var offset = 0
    while offset < samples.count {
        let end = min(offset + chunkFrames, samples.count)
        let chunk = pcmData(Array(samples[offset..<end]))
        output.append(contentsOf: toInt16(processor.process(chunk)))
        offset = end
    }
    return output
}

func rmsValue(_ samples: ArraySlice<Int16>) -> Double {
    guard !samples.isEmpty else { return 0 }
    var sum = 0.0
    for sample in samples {
        sum += Double(sample) * Double(sample)
    }
    return sqrt(sum / Double(samples.count))
}

func dbFS(_ rms: Double) -> Double {
    rms > 0 ? 20 * log10(rms / 32768.0) : -999
}

func peakValue(_ samples: ArraySlice<Int16>) -> Int {
    var peak = 0
    for sample in samples {
        let magnitude = abs(Int(sample))
        if magnitude > peak { peak = magnitude }
    }
    return peak
}

func window(_ samples: [Int16], from: Double, to: Double) -> ArraySlice<Int16> {
    let start = max(0, min(samples.count, Int((from * sampleRate).rounded())))
    let end = max(start, min(samples.count, Int((to * sampleRate).rounded())))
    return samples[start..<end]
}

func maxJump(_ samples: [Int16]) -> Int {
    guard samples.count > 1 else { return 0 }
    var result = 0
    var previous = Int(samples[0])
    for i in 1..<samples.count {
        let current = Int(samples[i])
        let jump = abs(current - previous)
        if jump > result { result = jump }
        previous = current
    }
    return result
}

// MARK: - Offline self test (no audio device, no wall-clock sleeps)

var selftestFailures = 0

func check(_ name: String, _ passed: Bool, _ detail: String) {
    print("\(passed ? "PASS" : "FAIL") \(name): \(detail)")
    if !passed { selftestFailures += 1 }
}

/// Fast gate: must freeze the AGC between phrases. The 2 ms lookahead
/// tail is skipped by measuring from tone_end+0.1 s.
func testFastGate() {
    let firstTone = toneSamples(seconds: 0.5, hz: 300, amplitude: 0.3)
    var seed: UInt32 = 0x5EED_1234
    let noise = noiseSamples(seconds: 3.0, amplitude: 10, seed: &seed)
    let secondTone = toneSamples(seconds: 0.6, hz: 300, amplitude: 0.3)
    let input = firstTone + noise + secondTone

    let processor = AudioProcessor(profile: .far)
    let output = runChunked(processor, input)
    guard output.count == input.count else {
        check("output length", false, "in=\(input.count) out=\(output.count)")
        return
    }

    let riseA = dbFS(rmsValue(window(output, from: 0.6, to: 0.7)))
        - dbFS(rmsValue(window(input, from: 0.6, to: 0.7)))
    let riseB = dbFS(rmsValue(window(output, from: 2.8, to: 2.9)))
        - dbFS(rmsValue(window(input, from: 2.8, to: 2.9)))
    check(
        "fast gate noise rise early",
        riseA < 4.0,
        String(format: "%.1f dB (limit < 4.0 dB)", riseA)
    )
    check(
        "fast gate noise rise late",
        riseB < 4.0,
        String(format: "%.1f dB (limit < 4.0 dB)", riseB)
    )

    // Second tone starts at 3.5 s. Skip the 2 ms lookahead, then compare the
    // first 20 ms with the last 100 ms of the tone.
    let onset = rmsValue(window(output, from: 3.503, to: 3.520))
    let steady = rmsValue(window(output, from: 3.9, to: 4.0))
    let onsetDelta = dbFS(onset) - dbFS(steady)
    check(
        "onset vs steady",
        abs(onsetDelta) < 3.0,
        String(format: "%.1f dB (limit < 3.0 dB)", onsetDelta)
    )

    // .close has gateThresholdDb == -120, exactly what digital silence charges
    // fastEnvDb to. The comparison must stay strict: otherwise the AGC tracks
    // during the silence and the next tone is several dB louder.
    let close = AudioProcessor(profile: .close)
    let loud = toneSamples(seconds: 0.3, hz: 300, amplitude: 0.3)
    let silence = [Int16](repeating: 0, count: Int(0.5 * sampleRate))
    let resumed = toneSamples(seconds: 0.1, hz: 300, amplitude: 0.3)
    let before = runChunked(close, loud)
    let quiet = runChunked(close, silence)
    let after = runChunked(close, resumed)

    let beforeRms = rmsValue(window(before, from: 0.25, to: 0.3))
    let quietRms = rmsValue(window(quiet, from: 0.4, to: 0.5))
    let afterRms = rmsValue(window(after, from: 0.04, to: 0.1))
    let frozenDelta = dbFS(afterRms) - dbFS(beforeRms)
    check(
        "close digital silence stays silent",
        quietRms == 0 || dbFS(quietRms) < -90,
        String(format: "%.1f dBFS", dbFS(quietRms))
    )
    check(
        "close silence freezes AGC",
        abs(frozenDelta) < 3.0,
        String(format: "%.1f dB (limit < 3.0 dB)", frozenDelta)
    )
}

/// Gain ramp: switching far -> close must ramp the 24 dB gain change, not snap it.
func testGainRamp() {
    let input = toneSamples(seconds: 1.2, hz: 300, amplitude: 0.006)
    let processor = AudioProcessor(profile: .far)
    let switchFrame = Int(0.5 * sampleRate)
    let chunk = 960
    var output: [Int16] = []
    output.reserveCapacity(input.count)
    var switched = false
    var offset = 0
    while offset < input.count {
        if !switched && offset >= switchFrame {
            processor.setProfile(.close)
            switched = true
        }
        let end = min(offset + chunk, input.count)
        output.append(contentsOf: toInt16(
            processor.process(pcmData(Array(input[offset..<end])))
        ))
        offset = end
    }
    let jump = maxJump(output)
    check(
        "far->close click",
        jump < 500,
        "maxJump=\(jump) (limit < 500)"
    )
}

/// Lookahead reset: reset() and the .off boundary must drop the 2 ms lookahead so stale
/// audio from before a gap cannot replay into the resumed stream.
func testResetLookahead() {
    let tone = toneSamples(seconds: 0.3, hz: 300, amplitude: 0.5)
    let silence = [Int16](repeating: 0, count: 960) // 20 ms

    // Sensitivity check: without a reset the lookahead tail is clearly there.
    let leaky = AudioProcessor(profile: .far)
    _ = runChunked(leaky, tone)
    let leak = runChunked(leaky, silence)
    let leakPeak = peakValue(leak.prefix(96))
    check(
        "lookahead leak without reset",
        leakPeak > 100,
        "peak=\(leakPeak) (expected > 100)"
    )

    // Runtime path: a >2 s input gap ends with processor.reset().
    let resetProcessor = AudioProcessor(profile: .far)
    _ = runChunked(resetProcessor, tone)
    resetProcessor.reset() // 3 s with no input
    let afterReset = runChunked(resetProcessor, silence)
    let resetPeak = peakValue(afterReset.prefix(96))
    check(
        "reset clears lookahead",
        resetPeak < 100,
        "peak=\(resetPeak) (limit < 100)"
    )

    // Profile path: entering/leaving .off must also clear the state.
    let toggled = AudioProcessor(profile: .shirt)
    _ = runChunked(toggled, tone)
    toggled.setProfile(.off)
    _ = runChunked(toggled, silence) // applies .off, which calls reset()
    toggled.setProfile(.shirt)
    let afterToggle = runChunked(toggled, silence)
    let togglePeak = peakValue(afterToggle.prefix(96))
    check(
        "off/on clears lookahead",
        togglePeak < 100,
        "peak=\(togglePeak) (limit < 100)"
    )
}

/// Odd carry: a trailing odd byte must be carried, not dropped or re-paired.
func testOddCarry() {
    var source = [UInt8](repeating: 0, count: 3000)
    for i in 0..<source.count {
        source[i] = UInt8(truncatingIfNeeded: i * 37 + 11)
    }
    let sourceData = Data(source)

    // .off is a byte passthrough: exact equality proves alignment survived.
    let bypass = AudioProcessor(profile: .off)
    var bypassOut = Data()
    var offset = 0
    while offset < source.count {
        let end = min(offset + 3, source.count)
        bypassOut.append(bypass.process(Data(source[offset..<end])))
        offset = end
    }
    check(
        "AudioProcessor off passthrough",
        bypassOut == sourceData,
        "in=\(sourceData.count) out=\(bypassOut.count)"
    )

    // An active profile still yields 3000 bytes = 1500 samples.
    let shirt = AudioProcessor(profile: .shirt)
    var shirtOut = Data()
    offset = 0
    while offset < source.count {
        let end = min(offset + 3, source.count)
        shirtOut.append(shirt.process(Data(source[offset..<end])))
        offset = end
    }
    check(
        "AudioProcessor odd carry",
        shirtOut.count == 3000,
        "bytes=\(shirtOut.count) samples=\(shirtOut.count / 2)"
    )

#if DSP_PROBE_WITH_RESAMPLER
    // DriftResampler at step 1.0: 1500 samples in, 1499 out (one lookahead),
    // and the output must be exactly the first 1499 samples.
    var samples = [Int16](repeating: 0, count: 1500)
    for i in 0..<samples.count {
        samples[i] = Int16(i * 3 - 2000)
    }
    let raw = pcmData(samples)
    let resampler = DriftResampler()
    var resampled: [Int16] = []
    offset = 0
    while offset < raw.count {
        let end = min(offset + 3, raw.count)
        resampled.append(contentsOf: toInt16(
            resampler.process(raw.subdata(in: offset..<end), step: 1.0)
        ))
        offset = end
    }
    let expected = Array(samples.prefix(1499))
    check(
        "DriftResampler odd carry count",
        resampled.count == 1499,
        "samples=\(resampled.count) (expected 1499)"
    )
    check(
        "DriftResampler odd carry values",
        resampled == expected,
        resampled == expected ? "exact" : "sample mismatch"
    )
#endif
}

/// Off passthrough: `.off` is a byte passthrough at every chunk size the reader can hand
/// over, including after an active profile warmed the filters/AGC/lookahead,
/// and an empty input stays empty.
func testOffPassthrough() {
    // A fresh instance per size: an odd byte carried by a previous case must
    // not make this one pass for the wrong reason.
    for size in [2, 4, 1920, 3000, 8192] {
        var source = [UInt8](repeating: 0, count: size)
        for i in 0..<size {
            source[i] = UInt8(truncatingIfNeeded: i * 37 + 11)
        }
        let input = Data(source)
        let bypass = AudioProcessor(profile: .off)
        let output = bypass.process(input)
        check(
            "off passthrough \(size)B",
            output == input,
            "in=\(input.count) out=\(output.count)"
        )
    }

    let empty = AudioProcessor(profile: .off)
    let emptyOutput = empty.process(Data())
    check(
        "off keeps an empty input empty",
        emptyOutput.isEmpty,
        "out=\(emptyOutput.count)"
    )

    // Warm .shirt so its state is non-trivial, then switch to .off: every
    // 1920 B chunk must come out byte-identical (the off-boundary reset drops
    // the DSP state instead of leaking it into the passthrough).
    let probe = toneSamples(seconds: 0.1, hz: 300, amplitude: 0.3)
    let probeData = pcmData(probe)
    let switched = AudioProcessor(profile: .shirt)
    _ = runChunked(switched, toneSamples(seconds: 0.1, hz: 300, amplitude: 0.3))
    switched.setProfile(.off)
    var identical = true
    var offset = 0
    while offset < probeData.count {
        let end = min(offset + 1920, probeData.count)
        let chunk = probeData.subdata(in: offset..<end)
        if switched.process(chunk) != chunk {
            identical = false
            break
        }
        offset = end
    }
    check(
        "shirt warm -> off passthrough",
        identical,
        "bytes=\(probeData.count)"
    )

    // Control: the same input through .shirt must differ, otherwise the
    // passthrough assertion above has no discriminating power.
    let active = AudioProcessor(profile: .shirt)
    let activeOutput = pcmData(runChunked(active, probe))
    check(
        "control: shirt output differs from the input",
        activeOutput != probeData,
        "bytes=\(activeOutput.count)"
    )
}

#if DSP_PROBE_WITH_RESAMPLER
let resamplerChecksEnabled = true
#else
/// The default probe build links AudioProcessor.swift only, so DriftResampler
/// does not exist in that binary and the resampler half is opt-in.
let resamplerChecksEnabled = false
#endif

func runSelfTest() -> Bool {
    selftestFailures = 0
    testFastGate()
    testGainRamp()
    testResetLookahead()
    testOddCarry()
    testOffPassthrough()
    if selftestFailures == 0 {
        print(
            resamplerChecksEnabled
                ? "SELFTEST PASSED"
                : "SELFTEST PASSED (DriftResampler checks skipped; rebuild with "
                    + "-D DSP_PROBE_WITH_RESAMPLER and bridge/DriftResampler.swift)"
        )
        return true
    }
    print("SELFTEST FAILED (\(selftestFailures) check(s))")
    return false
}

// MARK: - Arguments

var profile = AudioProfile.shirt
var inputPath: String?
var outputPath: String?
var chunkFrames = 960
var switchTime: Double?
var switchProfile: AudioProfile?
var runSelftest = false
var index = 1
let args = CommandLine.arguments

func parseStrictProfile(_ raw: String, flag: String) -> AudioProfile {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard let parsed = AudioProfile(rawValue: value) else {
        fail(
            "unknown \(flag) value: \(raw) (expected off|far|shirt|close)",
            code: 2
        )
    }
    return parsed
}

while index < args.count {
    switch args[index] {
    case "--profile":
        guard index + 1 < args.count else {
            fail("missing --profile value", code: 2)
        }
        profile = parseStrictProfile(args[index + 1], flag: "--profile")
        index += 2
    case "--in":
        guard index + 1 < args.count else {
            fail("missing --in value", code: 2)
        }
        inputPath = args[index + 1]
        index += 2
    case "--out":
        guard index + 1 < args.count else {
            fail("missing --out value", code: 2)
        }
        outputPath = args[index + 1]
        index += 2
    case "--chunk":
        guard index + 1 < args.count, let value = Int(args[index + 1]) else {
            fail("bad --chunk value", code: 2)
        }
        chunkFrames = value
        index += 2
    case "--switch":
        guard index + 1 < args.count else {
            fail("missing --switch value", code: 2)
        }
        let parts = String(args[index + 1]).split(
            separator: ":",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard parts.count == 2, let seconds = Double(parts[0]), seconds > 0 else {
            fail(
                "bad --switch value: \(args[index + 1]) " +
                "(expected <seconds>:<profile>)",
                code: 2
            )
        }
        switchTime = seconds
        switchProfile = parseStrictProfile(String(parts[1]), flag: "--switch")
        index += 2
    case "--selftest":
        runSelftest = true
        index += 1
    default:
        fail("unknown argument: \(args[index])", code: 2)
    }
}

if runSelftest {
    exit(runSelfTest() ? 0 : 1)
}

guard let inputPath, let outputPath else {
    fail(
        "usage: dsp_probe --profile <off|far|shirt|close> --in <raw> " +
        "--out <raw> [--chunk 960] [--switch <seconds>:<profile>] " +
        "| --selftest",
        code: 2
    )
}

// MARK: - Manual probe

let input = try Data(contentsOf: URL(fileURLWithPath: inputPath))
let processor = AudioProcessor(profile: profile)
let chunkBytes = max(2, chunkFrames * 2)
let switchByte = switchTime.map { max(0, Int(($0 * sampleRate).rounded()) * 2) }
var switched = switchProfile == nil
var output = Data()
var offset = 0
while offset < input.count {
    if !switched, let switchByte, let switchProfile, offset >= switchByte {
        processor.setProfile(switchProfile)
        switched = true
    }
    var end = min(offset + chunkBytes, input.count)
    if !switched, let switchByte, switchByte > offset, switchByte < end {
        end = switchByte
    }
    output.append(processor.process(input.subdata(in: offset..<end)))
    offset = end
}
try output.write(to: URL(fileURLWithPath: outputPath))

let before = metrics(input)
let after = metrics(output)
print(
    "profile=\(profile.rawValue) " +
    "in[rms=\(String(format: "%.1f", before.rms)) peak=\(String(format: "%.1f", before.peak)) " +
    "clip=\(before.clip) jump=\(before.maxJump)] " +
    "out[rms=\(String(format: "%.1f", after.rms)) peak=\(String(format: "%.1f", after.peak)) " +
    "clip=\(after.clip) jump=\(after.maxJump)]"
)
