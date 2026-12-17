import Foundation

// Sample-by-sample comparison of the production sound-field processor against
// the frozen reference in ReferenceAudioProcessor.swift.
//
// Both implementations see exactly the same synthetic PCM (48 kHz / mono /
// PCM16). The production processor may schedule its AGC and expander gain
// updates in small blocks; the reference updates them every sample. The
// outputs must stay within the tolerances printed below, `.off` must remain a
// byte-exact passthrough, and a reset must make the next chunk indistinguishable
// from a brand-new instance. A non-finite sample would surface as a clamped
// ±32767, so the linear (`lin*`) cases pin a peak below the limiter threshold
// to prove neither implementation produced one.
//
// Every signal, seed and level here is pinned. Narrowing the list, dropping the
// 240-case step scan or relaxing a limit turns the runner red on purpose: the
// tolerances are the whole point of the comparison.
//
// Build and run:
//   swiftc -O -swift-version 5 -o dsp_equivalence \
//     bridge/AudioProcessor.swift bridge/DriftResampler.swift \
//     bridge/tests/dsp/ReferenceAudioProcessor.swift bridge/tests/dsp/main.swift
//   ./dsp_equivalence            # print one line per case, then the verdict
//   ./dsp_equivalence --bench    # extra timing line, never part of the gate
//
// `bridge/tests/run-dsp-equivalence-tests.sh` owns the final
// DSP-EQUIVALENCE line; this program ends with DSP-COMPARE.

let sampleRateHz = 48_000.0

/// Per-sample difference limit in 16-bit steps (≈1e-3 of full scale).
let maxSampleDelta = 32
/// RMS of the per-sample difference, in 16-bit steps.
let maxRmsDelta = 2.0
/// Share of samples allowed to differ by more than 8 steps.
let maxOver8Fraction = 0.005
/// The 2 ms lookahead limiter threshold in 16-bit steps
/// (round(32767 * 10^(-3/20))). The `lin*` inputs sit 34 dB below full scale,
/// so a finite output never comes near it. The processor clamps to Int16
/// before converting, and a non-finite sample clamps to full scale instead of
/// trapping, so a sample at the clamp in a linear case is exactly how a NaN
/// would surface through the 16-bit API.
let maxLinearPeak = 23197

// MARK: - Deterministic signal generation

func secondsToSamples(_ seconds: Double) -> Int {
    Int((seconds * sampleRateHz).rounded())
}

func dbToLinear(_ db: Double) -> Double {
    pow(10.0, db / 20.0)
}

func quantize(_ value: Double) -> Int16 {
    Int16(max(-32768.0, min(32767.0, value.rounded())))
}

/// The same 64-bit LCG for every run; values land in [-1, 1).
struct NoiseGenerator {
    var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(Int32(truncatingIfNeeded: state >> 33)) / Float(Int32.max)
    }
}

func sineSignal(_ seconds: Double, _ hz: Double, _ amplitude: Double) -> [Int16] {
    let count = secondsToSamples(seconds)
    var out = [Int16](repeating: 0, count: count)
    for i in 0..<count {
        let phase = 2.0 * Double.pi * hz * Double(i) / sampleRateHz
        out[i] = quantize(amplitude * 32767.0 * sin(phase))
    }
    return out
}

func noiseSignal(_ seconds: Double, _ amplitude: Double, seed: UInt64) -> [Int16] {
    let count = secondsToSamples(seconds)
    var generator = NoiseGenerator(seed: seed)
    var out = [Int16](repeating: 0, count: count)
    for i in 0..<count {
        out[i] = quantize(Double(generator.next()) * amplitude * 32767.0)
    }
    return out
}

func silenceSignal(_ seconds: Double) -> [Int16] {
    [Int16](repeating: 0, count: secondsToSamples(seconds))
}

/// Alternating full-scale blocks; `periodSamples` = 48 is a 1 kHz square.
func squareSignal(_ seconds: Double, periodSamples: Int) -> [Int16] {
    let count = secondsToSamples(seconds)
    var out = [Int16](repeating: 0, count: count)
    let half = max(1, periodSamples / 2)
    for i in 0..<count {
        out[i] = (i / half) % 2 == 0 ? 32767 : -32768
    }
    return out
}

func dcSignal(_ seconds: Double, value: Int16) -> [Int16] {
    [Int16](repeating: value, count: secondsToSamples(seconds))
}

/// Alternating extremes at the Nyquist rate.
func nyquistSignal(_ seconds: Double) -> [Int16] {
    let count = secondsToSamples(seconds)
    var out = [Int16](repeating: 0, count: count)
    for i in 0..<count {
        out[i] = i % 2 == 0 ? 32767 : -32768
    }
    return out
}

func concatenated(_ parts: [[Int16]]) -> [Int16] {
    parts.flatMap { $0 }
}

func pcmData(_ samples: [Int16]) -> Data {
    samples.withUnsafeBufferPointer { Data(buffer: $0) }
}

// MARK: - Feeding the processors

/// One `process()` call. A non-nil profile is pushed right before the call, so
/// a pending profile change is always picked up by the next chunk.
struct Step {
    let profile: AudioProfile?
    let chunk: Data
}

func makeSteps(_ samples: [Int16], profile: AudioProfile?, chunkSamples: Int) -> [Step] {
    var out: [Step] = []
    var index = 0
    var first = true
    while index < samples.count {
        let end = min(samples.count, index + chunkSamples)
        let piece = Array(samples[index..<end])
        out.append(Step(profile: first ? profile : nil, chunk: pcmData(piece)))
        first = false
        index = end
    }
    return out
}

func byteChunks(_ data: Data, sizes: [Int]) -> [Data] {
    let bytes = [UInt8](data)
    var out: [Data] = []
    var offset = 0
    var index = 0
    while offset < bytes.count {
        let size = max(1, sizes[index % sizes.count])
        let end = min(bytes.count, offset + size)
        out.append(Data(bytes[offset..<end]))
        offset = end
        index += 1
    }
    return out
}

func runProduction(_ steps: [Step], profile: AudioProfile) -> Data {
    let processor = AudioProcessor(profile: profile)
    var out = Data()
    for step in steps {
        if let next = step.profile {
            processor.setProfile(next)
        }
        out.append(processor.process(step.chunk))
    }
    return out
}

func runReference(_ steps: [Step], profile: AudioProfile) -> Data {
    let processor = ReferenceAudioProcessor(profile: profile)
    var out = Data()
    for step in steps {
        if let next = step.profile {
            processor.setProfile(next)
        }
        out.append(processor.process(step.chunk))
    }
    return out
}

func inputData(_ steps: [Step]) -> Data {
    var out = Data()
    for step in steps {
        out.append(step.chunk)
    }
    return out
}

// MARK: - Comparison and reporting

struct Comparison {
    let samples: Int
    let maxDelta: Int
    let rmsDelta: Double
    let over8: Int
    let clipsProduction: Int
    let clipsReference: Int
    /// Largest |sample| of each side. Used by the no-NaN check: a non-finite
    /// value is clamped to full scale by the Int16 conversion.
    let productionPeak: Int
    let referencePeak: Int

    var over8Fraction: Double {
        samples == 0 ? 0 : Double(over8) / Double(samples)
    }
}

func compare(_ production: Data, _ reference: Data) -> Comparison {
    let count = min(production.count, reference.count) / 2
    var maxDelta = 0
    var over8 = 0
    var clipsProduction = 0
    var clipsReference = 0
    var productionPeak = 0
    var referencePeak = 0
    var squareSum = 0.0
    production.withUnsafeBytes { productionRaw in
        reference.withUnsafeBytes { referenceRaw in
            let a = productionRaw.bindMemory(to: Int16.self)
            let b = referenceRaw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let va = Int(a[i])
                let vb = Int(b[i])
                let magnitudeA = abs(va)
                let magnitudeB = abs(vb)
                if magnitudeA > productionPeak { productionPeak = magnitudeA }
                if magnitudeB > referencePeak { referencePeak = magnitudeB }
                let delta = abs(va - vb)
                if delta > maxDelta { maxDelta = delta }
                if delta > 8 { over8 += 1 }
                squareSum += Double(delta) * Double(delta)
                if magnitudeA >= 32760 { clipsProduction += 1 }
                if magnitudeB >= 32760 { clipsReference += 1 }
            }
        }
    }
    let rms = count > 0 ? sqrt(squareSum / Double(count)) : 0
    return Comparison(
        samples: count,
        maxDelta: maxDelta,
        rmsDelta: rms,
        over8: over8,
        clipsProduction: clipsProduction,
        clipsReference: clipsReference,
        productionPeak: productionPeak,
        referencePeak: referencePeak
    )
}

var failures: [String] = []
var caseCount = 0

func record(_ message: String) {
    failures.append(message)
}

struct CaseResult {
    let comparison: Comparison
    let output: Data
    let input: Data
}

@discardableResult
func evaluate(
    _ label: String,
    profile: AudioProfile,
    steps: [Step],
    echo: Bool = true
) -> CaseResult {
    caseCount += 1
    let production = runProduction(steps, profile: profile)
    let reference = runReference(steps, profile: profile)
    let input = inputData(steps)

    if production.count != reference.count {
        record("\(label): output length \(production.count) != reference \(reference.count)")
        return CaseResult(
            comparison: Comparison(samples: 0, maxDelta: 0, rmsDelta: 0, over8: 0,
                                   clipsProduction: 0, clipsReference: 0,
                                   productionPeak: 0, referencePeak: 0),
            output: production,
            input: input
        )
    }

    let comparison = compare(production, reference)
    if comparison.maxDelta > maxSampleDelta {
        record("\(label): per-sample delta \(comparison.maxDelta) > \(maxSampleDelta) LSB")
    }
    if comparison.rmsDelta > maxRmsDelta {
        record(String(format: "%@: rms delta %.2f > %.2f LSB", label, comparison.rmsDelta, maxRmsDelta))
    }
    if comparison.over8Fraction > maxOver8Fraction {
        record(String(format: "%@: %.3f%% of samples differ by more than 8 LSB (limit %.1f%%)",
                      label, comparison.over8Fraction * 100, maxOver8Fraction * 100))
    }
    if comparison.clipsProduction != comparison.clipsReference {
        record("\(label): clipped sample count \(comparison.clipsProduction) != reference \(comparison.clipsReference)")
    }
    // No-NaN assertion. A 16-bit buffer cannot carry NaN: `process` clamps
    // before converting, and a non-finite value clamps to full scale instead
    // of trapping. Whenever the reference output stays below the limiter
    // threshold, a production sample at the clamp can therefore only come from
    // a non-finite (or wildly overflowing) value.
    if comparison.referencePeak < maxLinearPeak && comparison.productionPeak >= maxLinearPeak {
        record("\(label): production peak \(comparison.productionPeak) reaches the ±32767 clamp where the reference stays linear (\(comparison.referencePeak) < \(maxLinearPeak)); a non-finite sample converts to exactly this")
    }
    if echo {
        print(String(format: "%-34@ max=%2d rms=%.2f over8=%.3f%% clip=%d/%d",
                     label as NSString,
                     comparison.maxDelta,
                     comparison.rmsDelta,
                     comparison.over8Fraction * 100,
                     comparison.clipsProduction,
                     comparison.clipsReference))
    }
    return CaseResult(comparison: comparison, output: production, input: input)
}

func differs(_ input: Data, _ output: Data) -> Bool {
    let count = min(input.count, output.count) / 2
    var any = false
    input.withUnsafeBytes { inputRaw in
        output.withUnsafeBytes { outputRaw in
            let a = inputRaw.bindMemory(to: Int16.self)
            let b = outputRaw.bindMemory(to: Int16.self)
            for i in 0..<count where a[i] != b[i] {
                any = true
                break
            }
        }
    }
    return any
}

func isAllZero(_ data: Data) -> Bool {
    let count = data.count / 2
    var zero = true
    data.withUnsafeBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in 0..<count where samples[i] != 0 {
            zero = false
            break
        }
    }
    return zero
}

// MARK: - Signals under test

let speechSignal = concatenated([
    sineSignal(0.2, 220, 0.2),
    noiseSignal(0.15, 0.006, seed: 20),
    sineSignal(0.2, 220, 0.2),
    noiseSignal(0.15, 0.006, seed: 21),
    sineSignal(0.2, 220, 0.2),
    noiseSignal(0.15, 0.006, seed: 22),
    sineSignal(0.2, 220, 0.2),
    noiseSignal(0.15, 0.006, seed: 23),
    silenceSignal(1.5),
    sineSignal(0.4, 330, 0.2),
])

let transientSignal = concatenated([
    sineSignal(0.3, 1000, 0.9), silenceSignal(0.2),
    sineSignal(0.3, 1000, 0.9), silenceSignal(0.2),
    sineSignal(0.3, 1000, 0.9), silenceSignal(0.2),
])

let loudSilenceSignal = concatenated([sineSignal(0.5, 440, 0.9), silenceSignal(0.5)])

let linBurstsSignal = concatenated([
    sineSignal(0.04, 800, 0.02), silenceSignal(0.06),
    sineSignal(0.04, 800, 0.02), silenceSignal(0.06),
    sineSignal(0.04, 800, 0.02), silenceSignal(0.06),
    sineSignal(0.04, 800, 0.02), silenceSignal(0.06),
    sineSignal(0.04, 800, 0.02), silenceSignal(0.06),
    sineSignal(0.04, 800, 0.02), silenceSignal(0.06),
])

let stepDown20Signal = concatenated([
    noiseSignal(0.3, dbToLinear(-40), seed: 41),
    sineSignal(0.5, 300, dbToLinear(-20)),
])

let stepUp09Signal = concatenated([
    noiseSignal(0.3, dbToLinear(-40), seed: 43),
    sineSignal(0.5, 300, 0.9),
])

/// The pre-scan family: level, tone, silence, and both step shapes.
let mainSignals: [(String, [Int16])] = [
    ("sine0.5", sineSignal(3.0, 300, 0.5)),
    ("noise0.88", noiseSignal(2.0, 0.88, seed: 7)),
    ("noise0.05", noiseSignal(2.0, 0.05, seed: 11)),
    ("transient", transientSignal),
    ("loudSilence", loudSilenceSignal),
    ("quiet", silenceSignal(1.0)),
    ("speech", speechSignal),
    ("linSine", sineSignal(2.0, 500, 0.02)),
    ("linNoise", noiseSignal(2.0, 0.02, seed: 31)),
    ("linBursts", linBurstsSignal),
    ("step-40to-20", stepDown20Signal),
    ("step-40to09", stepUp09Signal),
]

/// Boundary shapes: the limiter and the clamps are the only things between
/// these and integer overflow in either implementation.
let boundarySignals: [(String, [Int16])] = [
    ("square1k", squareSignal(0.5, periodSamples: 48)),
    ("dcPlusFs", dcSignal(0.5, value: 32767)),
    ("dcMinusFs", dcSignal(0.5, value: -32768)),
    ("nyquist", nyquistSignal(0.5)),
]

let activeProfiles: [AudioProfile] = [.far, .shirt, .close]

// MARK: - 1. Main signal family

print("DSP equivalence: production vs frozen reference (48 kHz / mono / PCM16)")
print(String(format: "limits: per-sample |delta| <= %d LSB, rms <= %.1f LSB, >8 LSB <= %.1f%%, equal clip counts",
             maxSampleDelta, maxRmsDelta, maxOver8Fraction * 100))

for (name, samples) in mainSignals {
    for profile in activeProfiles {
        let steps = makeSteps(samples, profile: profile, chunkSamples: 1920)
        let result = evaluate("\(profile.rawValue)/\(name)", profile: profile, steps: steps)
        if name == "quiet" {
            if !isAllZero(result.output) {
                record("\(profile.rawValue)/\(name): all-zero input must produce all-zero output")
            }
        } else if !differs(result.input, result.output) {
            record("\(profile.rawValue)/\(name): output is identical to the input; the profile did nothing")
        }
        // The `lin*` cases are the pinned no-NaN probe: 34 dB below full scale,
        // so a finite output stays far below the limiter threshold. A sample at
        // the clamp means a non-finite value was converted (NaN clamps to full
        // scale instead of trapping), and the reference peak proves the case is
        // still linear.
        if name.hasPrefix("lin") {
            if result.comparison.productionPeak >= maxLinearPeak {
                record("\(profile.rawValue)/\(name): production peak \(result.comparison.productionPeak) >= \(maxLinearPeak) with an input 34 dB below full scale (non-finite sample?)")
            }
            if result.comparison.referencePeak >= maxLinearPeak {
                record("\(profile.rawValue)/\(name): reference peak \(result.comparison.referencePeak) >= \(maxLinearPeak); the no-NaN probe is no longer a linear case")
            }
        }
    }
}

// MARK: - 2. Unaligned chunks (odd byte counts)

for profile in activeProfiles {
    let raw = pcmData(concatenated([speechSignal, speechSignal]))
    var steps: [Step] = []
    for chunk in byteChunks(raw, sizes: [333, 777]) {
        steps.append(Step(profile: steps.isEmpty ? profile : nil, chunk: chunk))
    }
    let result = evaluate("\(profile.rawValue)/oddChunks", profile: profile, steps: steps)
    if !differs(result.input, result.output) {
        record("\(profile.rawValue)/oddChunks: output is identical to the input; the profile did nothing")
    }
}

// MARK: - 3. Profile switching, including a carry across a change

do {
    var steps: [Step] = []
    steps.append(contentsOf: makeSteps(speechSignal, profile: .shirt, chunkSamples: 960))
    steps.append(contentsOf: makeSteps(speechSignal, profile: .far, chunkSamples: 960))
    steps.append(contentsOf: makeSteps(speechSignal, profile: .close, chunkSamples: 960))
    steps.append(contentsOf: makeSteps(speechSignal, profile: .shirt, chunkSamples: 960))
    let result = evaluate("switch/shirt-far-close-shirt", profile: .shirt, steps: steps)
    if !differs(result.input, result.output) {
        record("switch/shirt-far-close-shirt: output is identical to the input; the profiles did nothing")
    }
}

do {
    let raw = pcmData(Array(speechSignal.prefix(501)))
    var steps: [Step] = []
    for (index, chunk) in byteChunks(raw, sizes: [333]).enumerated() {
        let profile: AudioProfile? = index == 0 ? .shirt : (index == 1 ? .far : nil)
        steps.append(Step(profile: profile, chunk: chunk))
    }
    evaluate("carry/profile-change", profile: .shirt, steps: steps)
}

// MARK: - 4. `.off` is a byte-exact passthrough

do {
    let samples = Array(speechSignal.prefix(4801))
    let raw = pcmData(samples)
    let chunks = byteChunks(raw, sizes: [333, 777, 1, 1500])
    let processor = AudioProcessor(profile: .off)
    var output = Data()
    for chunk in chunks {
        output.append(processor.process(chunk))
    }
    if output != raw {
        record(".off must return the spliced input bytes unchanged (odd sizes 333/777/1/1500)")
    }

    // A trailing odd byte is held back, not dropped.
    let processor2 = AudioProcessor(profile: .off)
    var padded = raw
    padded.append(0x7f)
    var output2 = Data()
    for chunk in byteChunks(padded, sizes: [999, 1000]) {
        output2.append(processor2.process(chunk))
    }
    if output2 != raw {
        record(".off must carry a trailing odd byte into the next call instead of emitting it")
    }

    // Round trip: off -> shirt -> off. Crossing the bypass boundary resets the
    // streaming state, so the second `.off` chunk is byte-exact again.
    let roundTrip = AudioProcessor(profile: .off)
    let warm = pcmData(Array(speechSignal.prefix(960)))
    _ = roundTrip.process(warm)
    roundTrip.setProfile(.shirt)
    _ = roundTrip.process(warm)
    roundTrip.setProfile(.off)
    let offChunk = pcmData(Array(speechSignal.prefix(1440)))
    if roundTrip.process(offChunk) != offChunk {
        record(".off after a shirt segment must be byte-exact passthrough again")
    }
    caseCount += 1
    print("off/passthrough                     byte-exact spliced input, odd-byte carry held back")
}

// MARK: - 5. Boundary shapes, four profiles each

for (name, samples) in boundarySignals {
    for profile in AudioProfile.allCases {
        let steps = makeSteps(samples, profile: profile, chunkSamples: 1920)
        let result = evaluate("\(profile.rawValue)/\(name)", profile: profile, steps: steps)
        if profile == .off {
            if result.output != result.input {
                record("off/\(name): .off must be a byte-exact passthrough")
            }
        } else if !differs(result.input, result.output) {
            record("\(profile.rawValue)/\(name): output is identical to the input; the profile did nothing")
        }
    }
}

// MARK: - 6. `reset()` equals a brand-new instance

func checkResetDeterminism() {
    caseCount += 1
    let chunks = makeSteps(speechSignal, profile: nil, chunkSamples: 1920).map { $0.chunk }

    let production = AudioProcessor(profile: .shirt)
    var firstPass = Data()
    for chunk in chunks {
        firstPass.append(production.process(chunk))
    }
    production.reset()
    var afterReset = Data()
    for chunk in chunks {
        afterReset.append(production.process(chunk))
    }
    let freshProduction = AudioProcessor(profile: .shirt)
    var freshOutput = Data()
    for chunk in chunks {
        freshOutput.append(freshProduction.process(chunk))
    }
    if afterReset != freshOutput {
        record("reset(): production output after reset differs from a brand-new instance")
    }

    let reference = ReferenceAudioProcessor(profile: .shirt)
    var referenceAfterReset = Data()
    _ = reference.process(chunks[0])
    reference.reset()
    for chunk in chunks {
        referenceAfterReset.append(reference.process(chunk))
    }
    let freshReference = ReferenceAudioProcessor(profile: .shirt)
    var freshReferenceOutput = Data()
    for chunk in chunks {
        freshReferenceOutput.append(freshReference.process(chunk))
    }
    if referenceAfterReset != freshReferenceOutput {
        record("reset(): reference output after reset differs from a brand-new instance (harness bug)")
    }
    print("reset/determinism                   next chunk byte-equal to a fresh instance")
}

checkResetDeterminism()

// MARK: - 7. Step scan: 10 seeds x 4 tail levels x tone/noise tail x 3 profiles

func runStepScan() {
    let tailLevelsDb: [Double] = [-30, -20, -10, -3]
    var scanCases = 0
    var worstMax = 0
    var worstMaxLabel = "-"
    var worstRms = 0.0
    var worstOver8 = 0.0
    var worstOver8Label = "-"

    for seed in 41...50 {
        let head = noiseSignal(0.3, dbToLinear(-40), seed: UInt64(seed))
        for levelDb in tailLevelsDb {
            for kind in 0..<2 {
                let tail: [Int16]
                let kindName: String
                if kind == 0 {
                    tail = sineSignal(0.5, 300, dbToLinear(levelDb))
                    kindName = "sine"
                } else {
                    tail = noiseSignal(0.5, dbToLinear(levelDb), seed: UInt64(seed + 500))
                    kindName = "noise"
                }
                let signal = concatenated([head, tail])
                for profile in activeProfiles {
                    scanCases += 1
                    let label = "scan/\(profile.rawValue)/seed\(seed)/\(kindName)/\(Int(levelDb))dBFS"
                    let result = evaluate(
                        label,
                        profile: profile,
                        steps: makeSteps(signal, profile: profile, chunkSamples: 1920),
                        echo: false
                    )
                    let comparison = result.comparison
                    if comparison.maxDelta > worstMax {
                        worstMax = comparison.maxDelta
                        worstMaxLabel = label
                        worstRms = comparison.rmsDelta
                    }
                    if comparison.over8Fraction > worstOver8 {
                        worstOver8 = comparison.over8Fraction
                        worstOver8Label = label
                    }
                    if !differs(result.input, result.output) {
                        record("\(label): output is identical to the input; the profile did nothing")
                    }
                }
            }
        }
    }

    print(String(format: "scan: cases=%d worstMax=%d (%.2f rms) at %@; worstOver8=%.3f%% at %@",
                 scanCases, worstMax, worstRms, worstMaxLabel, worstOver8 * 100, worstOver8Label))
    if scanCases != 240 {
        record("step scan must keep all 240 cases, generated \(scanCases)")
    }
}

runStepScan()

// MARK: - Optional timing report (never part of the gate)

if CommandLine.arguments.contains("--bench") {
    let benchSignal = noiseSignal(5.0, 0.3, seed: 99)
    let steps = makeSteps(benchSignal, profile: .shirt, chunkSamples: 1920)

    func milliseconds(_ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        let end = DispatchTime.now().uptimeNanoseconds
        return Double(end - start) / 1_000_000.0
    }

    let production = milliseconds { _ = runProduction(steps, profile: .shirt) }
    let reference = milliseconds { _ = runReference(steps, profile: .shirt) }
    print(String(format: "bench: production=%.1fms reference=%.1fms (information only, not a gate)",
                 production, reference))
}

// MARK: - Verdict

if failures.isEmpty {
    print("DSP-COMPARE: PASS (\(caseCount) cases)")
    exit(0)
}
for failure in failures {
    print("  FAIL \(failure)")
}
print("DSP-COMPARE: FAILED (\(failures.count) failures, \(caseCount) cases)")
exit(1)
