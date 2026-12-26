import Foundation

/// Software "sound field" presets for the PCM bridge.
///
/// The D3200 has no protocol command for a hardware scene mode, so placement
/// compensation has to happen here, before the samples are handed to
/// AVAudioPlayerNode. The chain is intentionally small and streaming-safe:
///
///   high-pass -> optional presence shelf -> slow AGC -> expander -> limiter
///
/// Everything stays 48 kHz / PCM16 / mono. The limiter has 2 ms of lookahead
/// so close-talk plosives cannot reach the virtual device at full scale.
///
/// The AGC and the expander decide their linear gain once per four samples
/// (0.083 ms at 48 kHz) and interpolate linearly across the block; the two
/// 30 ms ramps and the 2 ms lookahead limiter still run per sample. The
/// per-sample difference against the previous every-sample implementation is
/// bounded by the offline equivalence test in `bridge/tests/dsp/`.
enum AudioProfile: String, CaseIterable {
    case off
    case far
    case shirt
    case close

    static func parse(_ raw: String?) -> AudioProfile {
        guard let raw else { return .off }
        let value = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !value.isEmpty else { return .off }
        return AudioProfile(rawValue: value) ?? .off
    }
}

struct AudioProfileSettings {
    var highPassHz: Float
    var presenceHz: Float
    var presenceDb: Float
    var targetRmsDb: Float
    var maxGainDb: Float
    var minGainDb: Float
    var gateThresholdDb: Float
    var gateRatio: Float
    var limiterDb: Float

    static func forProfile(_ profile: AudioProfile) -> AudioProfileSettings? {
        switch profile {
        case .off:
            return nil
        case .far:
            // Low level + room noise. Boost hard, but only while speech is
            // present, and pull down the noise floor between phrases.
            return AudioProfileSettings(
                highPassHz: 90,
                presenceHz: 2500,
                presenceDb: 1.5,
                targetRmsDb: -20,
                maxGainDb: 26,
                minGainDb: -20,
                gateThresholdDb: -58,
                gateRatio: 1.5,
                limiterDb: -3
            )
        case .shirt:
            // Clipped to clothing: remove body/clothing rumble, moderate
            // leveling. This is the default for everyday use.
            return AudioProfileSettings(
                highPassHz: 130,
                presenceHz: 2500,
                presenceDb: 0,
                targetRmsDb: -20,
                maxGainDb: 16,
                minGainDb: -20,
                gateThresholdDb: -62,
                gateRatio: 1.25,
                limiterDb: -3
            )
        case .close:
            // Pointed at the mouth: mostly attenuation and peak protection.
            // A close mic has a strong proximity boost; keep more low end out
            // than the collar preset, and never add gain on top of a plosive.
            return AudioProfileSettings(
                highPassHz: 170,
                presenceHz: 2500,
                presenceDb: 0,
                targetRmsDb: -20,
                maxGainDb: 2,
                minGainDb: -30,
                gateThresholdDb: -120,
                gateRatio: 1,
                limiterDb: -3
            )
        }
    }
}

final class AudioProcessor {
    private let sampleRate: Float
    private let lock = NSLock()
    private var pendingProfile: AudioProfile?
    private var currentProfile: AudioProfile = .off
    private var settings: AudioProfileSettings?

    private var highPass = Biquad()
    private var presence = Biquad()

    private let lookahead: Int
    private var delayLine: [Float]
    private var delayIndex = 0

    private var agcEnv: Float = 0
    /// Fast speech-presence detector; only this one may open the AGC gate.
    private var agcFastEnv: Float = 0
    private var agcGainDb: Float = 0
    private var agcInitialized = false
    private var agcRampRemaining = 0
    private var agcRampTargetDb: Float = 0
    /// True while the 30 ms first-onset ramp follows the live desired gain.
    private var agcRampFollowsDesired = false

    private var gateGainDb: Float = 0

    private var limiterEnv: Float = 0
    private var limiterGain: Float = 1

    /// Trailing byte of an unaligned chunk, carried to the next call.
    private var pendingOdd: UInt8?

    private let envAttack: Float
    private let envRelease: Float
    private let fastAttack: Float
    private let fastRelease: Float
    private let agcAttack: Float
    private let agcRelease: Float
    private let gateOpen: Float
    private let gateClose: Float
    private let limiterAttack: Float
    private let limiterRelease: Float

    /// Gain updates run once per this many samples. Four samples is 0.083 ms
    /// at 48 kHz, far below the 5-400 ms envelope time constants in the hot
    /// path, so the audible curve is unchanged while the per-sample `log10` /
    /// `pow` work on the hot path disappears.
    private static let gainBlockSamples = 4

    /// The interpolation step per sample: `1 / gainBlockSamples`.
    private var blockScale: Float { 1 / Float(AudioProcessor.gainBlockSamples) }

    /// `coeff^gainBlockSamples` for the four one-pole loops that decide gains:
    /// one block step is exactly four every-sample steps of the same loop.
    private let agcAttackBlock: Float
    private let agcReleaseBlock: Float
    private let gateOpenBlock: Float
    private let gateCloseBlock: Float

    /// Linear forms of the gate and limiter thresholds, precomputed per profile
    /// so the hot path compares linear envelopes instead of converting to dB.
    private var gateThresholdLinear: Float = 1
    private var limiterThreshold: Float = 1

    /// Samples left in the current AGC / gate block and the linear multiplier
    /// the block walks towards.
    private var agcBlockRemaining = 0
    private var gateBlockRemaining = 0
    private var agcMult: Float = 1
    private var agcMultTarget: Float = 1
    private var agcMultStep: Float = 0
    private var gateMult: Float = 1
    private var gateMultTarget: Float = 1
    private var gateMultStep: Float = 0

    /// Slow-envelope gate state. A crossing forces the next gate block to be
    /// recomputed instead of finishing the interpolated one.
    private var gateOpenState = false

    /// Previous AGC block target, used for the quarter-block lookahead. Stream
    /// state: cleared by `reset()` and invalidated by `apply()`.
    private var agcBlockDesiredDb: Float = 0
    private var agcBlockDesiredValid = false

    init(profile: AudioProfile, sampleRate: Float = 48000) {
        self.sampleRate = sampleRate
        self.lookahead = max(1, Int(0.002 * sampleRate))
        self.delayLine = [Float](repeating: 0, count: lookahead)
        self.envAttack = AudioProcessor.coeff(seconds: 0.010, sampleRate: sampleRate)
        self.envRelease = AudioProcessor.coeff(seconds: 0.150, sampleRate: sampleRate)
        // 5 ms / 10 ms: fast enough that a pause closes the AGC gate before
        // the noise floor can pump the gain back up between phrases.
        self.fastAttack = AudioProcessor.coeff(seconds: 0.005, sampleRate: sampleRate)
        self.fastRelease = AudioProcessor.coeff(seconds: 0.010, sampleRate: sampleRate)
        self.agcAttack = AudioProcessor.coeff(seconds: 0.060, sampleRate: sampleRate)
        self.agcRelease = AudioProcessor.coeff(seconds: 0.400, sampleRate: sampleRate)
        self.gateOpen = AudioProcessor.coeff(seconds: 0.010, sampleRate: sampleRate)
        self.gateClose = AudioProcessor.coeff(seconds: 0.200, sampleRate: sampleRate)
        self.limiterAttack = AudioProcessor.coeff(seconds: 0.00025, sampleRate: sampleRate)
        self.limiterRelease = AudioProcessor.coeff(seconds: 0.080, sampleRate: sampleRate)
        let block = Float(AudioProcessor.gainBlockSamples)
        self.agcAttackBlock = AudioProcessor.blockCoeff(seconds: 0.060, sampleRate: sampleRate, block: block)
        self.agcReleaseBlock = AudioProcessor.blockCoeff(seconds: 0.400, sampleRate: sampleRate, block: block)
        self.gateOpenBlock = AudioProcessor.blockCoeff(seconds: 0.010, sampleRate: sampleRate, block: block)
        self.gateCloseBlock = AudioProcessor.blockCoeff(seconds: 0.200, sampleRate: sampleRate, block: block)
        apply(profile)
    }

    /// Safe to call from any thread; the change is picked up at the next chunk.
    func setProfile(_ profile: AudioProfile) {
        lock.lock()
        pendingProfile = profile
        lock.unlock()
    }

    /// Drop all streaming state (filter memories, lookahead, AGC/limiter
    /// envelopes, carry byte) without touching the selected profile.
    ///
    /// The bridge calls this after an engine restart or a gap longer than 2 s:
    /// the 2 ms lookahead would otherwise replay audio from before the gap as
    /// soon as the stream resumes. Like `process`, this must only be called
    /// from the audio queue; `setProfile` is the thread-safe entry point.
    func reset() {
        for i in delayLine.indices {
            delayLine[i] = 0
        }
        delayIndex = 0
        highPass.resetState()
        presence.resetState()

        agcEnv = 0
        agcFastEnv = 0
        agcGainDb = 0
        agcInitialized = false
        agcRampRemaining = 0
        agcRampTargetDb = 0
        agcRampFollowsDesired = false

        gateGainDb = 0

        limiterEnv = 0
        limiterGain = 1

        agcMult = 1
        agcMultTarget = 1
        agcMultStep = 0
        gateMult = 1
        gateMultTarget = 1
        gateMultStep = 0
        agcBlockRemaining = 0
        gateBlockRemaining = 0
        gateOpenState = false
        agcBlockDesiredDb = 0
        agcBlockDesiredValid = false

        pendingOdd = nil
    }

    /// Process interleaved mono PCM16. The returned buffer has the same size
    /// for aligned input; a trailing odd byte, if any, is carried to the next
    /// call instead of being dropped.
    func process(_ input: Data) -> Data {
        takePendingProfile()

        // Splice any carried byte before deciding whether the processor is
        // bypassed, so byte alignment survives fragmented reads even in .off.
        var bytes = Data()
        if let odd = pendingOdd {
            bytes.append(odd)
            pendingOdd = nil
        }
        bytes.append(input)
        if bytes.count % 2 == 1 {
            pendingOdd = bytes.removeLast()
        }

        guard let settings, bytes.count >= 2 else { return bytes }

        let count = bytes.count / 2
        var output = Data(count: count * 2)
        bytes.withUnsafeBytes { sourceRaw in
            output.withUnsafeMutableBytes { destinationRaw in
                let source = sourceRaw.bindMemory(to: Int16.self)
                let destination = destinationRaw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let x = Float(source[i]) / 32768.0
                    let y = processSample(x, settings)
                    let clipped = min(1.0, max(-1.0, y))
                    destination[i] = Int16(
                        clamping: Int((clipped * 32767.0).rounded())
                    )
                }
            }
        }
        return output
    }

    private func takePendingProfile() {
        lock.lock()
        let next = pendingProfile
        pendingProfile = nil
        lock.unlock()
        if let next {
            apply(next)
        }
    }

    private func apply(_ profile: AudioProfile) {
        let previous = currentProfile
        currentProfile = profile

        // Crossing the bypass boundary drops all streaming state so stale
        // lookahead and filter tails cannot leak into the next active chunk.
        // Other profile switches keep the state (and the 2 ms lookahead).
        if (previous == .off) != (profile == .off) {
            reset()
        }

        guard let next = AudioProfileSettings.forProfile(profile) else {
            settings = nil
            return
        }

        if previous != profile {
            highPass.setHighPass(
                sampleRate: sampleRate,
                cutoff: next.highPassHz
            )
            if next.presenceDb == 0 {
                presence.setBypass()
            } else {
                presence.setHighShelf(
                    sampleRate: sampleRate,
                    frequency: next.presenceHz,
                    gainDb: next.presenceDb
                )
            }
        }

        // Never snap the gain when the new profile has a narrower range: a
        // step from e.g. +26 dB (far) to +2 dB (close) is an audible click.
        // Retarget the ramp instead; processSample moves agcGainDb towards
        // the target. If the gain is already in range this leaves an
        // in-progress first-onset ramp untouched.
        let clamped = min(next.maxGainDb, max(next.minGainDb, agcGainDb))
        if clamped != agcGainDb {
            agcRampTargetDb = clamped
            agcRampFollowsDesired = false
            agcRampRemaining = Int(0.030 * sampleRate)
        }

        gateGainDb = min(0, max(-40, gateGainDb))

        // Linear thresholds for the hot path: one pow per profile instead of
        // one per sample. The comparison against the linear envelope keeps the
        // same meaning as the dB comparison it replaces.
        gateThresholdLinear = pow(10, next.gateThresholdDb / 10)
        limiterThreshold = pow(10, next.limiterDb / 20)

        // A new profile means a new gain range and a new gate threshold: the
        // running block and the extrapolation history are no longer valid.
        agcBlockDesiredValid = false
        agcBlockDesiredDb = 0
        agcBlockRemaining = 0
        gateBlockRemaining = 0
        gateOpenState = agcEnv > gateThresholdLinear
        agcMultTarget = agcMult
        agcMultStep = 0
        gateMultTarget = gateMult
        gateMultStep = 0

        settings = next
    }

    private func processSample(
        _ input: Float,
        _ settings: AudioProfileSettings
    ) -> Float {
        var x = highPass.process(input)
        if settings.presenceDb != 0 {
            x = presence.process(x)
        }

        // Both level detectors stay per-sample: they are two multiply-adds and
        // feed every block decision below with the level at decision time.
        let square = x * x
        let envCoefficient = square > agcEnv ? envAttack : envRelease
        agcEnv = envCoefficient * agcEnv + (1 - envCoefficient) * square

        // Fast speech-presence detector. Gating the AGC on the slow envelope
        // alone keeps it open through pauses (150 ms release) and lets the
        // noise floor pump the gain up by 20+ dB between phrases.
        let fastCoefficient = square > agcFastEnv ? fastAttack : fastRelease
        agcFastEnv = fastCoefficient * agcFastEnv + (1 - fastCoefficient) * square

        // Linear comparison against the precomputed threshold: no log10 here.
        let gateIsOpen = agcFastEnv > gateThresholdLinear
        // A slow-envelope threshold crossing invalidates the running gate
        // block, so the interpolated ramp turns around at the crossing instead
        // of finishing a block that belongs to the other side.
        let slowGateOpen = agcEnv > gateThresholdLinear
        if slowGateOpen != gateOpenState {
            gateOpenState = slowGateOpen
            gateBlockRemaining = 0
        }

        let gateApplies = settings.gateRatio > 1 && settings.gateThresholdDb > -100
        // The level in dB is needed once per decision, never per sample.
        let needsAgcLevel = agcRampRemaining > 0
            || (gateIsOpen && (agcBlockRemaining <= 0 || !agcInitialized))
        let needsGateLevel = gateApplies && gateBlockRemaining <= 0
        let levelDb = (needsAgcLevel || needsGateLevel)
            ? 10 * log10(max(agcEnv, 1e-12))
            : 0

        if agcRampRemaining > 0 {
            // Profile-change ramps use a fixed target and run even while the
            // gate is closed; first-onset ramps follow the live desired gain.
            // This window is 30 ms long, so it keeps the every-sample shape.
            var desiredGain = settings.targetRmsDb - levelDb
            desiredGain = min(settings.maxGainDb, max(settings.minGainDb, desiredGain))
            if agcRampFollowsDesired {
                agcRampTargetDb = desiredGain
            }
            agcGainDb += (agcRampTargetDb - agcGainDb) / Float(agcRampRemaining)
            agcRampRemaining -= 1
            agcMult = pow(10, agcGainDb / 20)
            agcMultTarget = agcMult
            agcMultStep = 0
            agcBlockRemaining = 0
        } else if gateIsOpen {
            if !agcInitialized {
                // Ramp to the right level over 30 ms instead of snapping: a
                // jump in gain at the first speech onset is audible as a click.
                var desiredGain = settings.targetRmsDb - levelDb
                desiredGain = min(settings.maxGainDb, max(settings.minGainDb, desiredGain))
                agcInitialized = true
                agcRampTargetDb = desiredGain
                agcRampFollowsDesired = true
                agcRampRemaining = Int(0.030 * sampleRate)
                agcMult = pow(10, agcGainDb / 20)
                agcMultTarget = agcMult
                agcMultStep = 0
                agcBlockRemaining = 0
            } else {
                if agcBlockRemaining <= 0 {
                    // One adaptation per block. The target is extrapolated a
                    // quarter block ahead so the four-sample staircase tracks
                    // the every-sample curve instead of lagging it.
                    let blockDesired = min(
                        settings.maxGainDb,
                        max(settings.minGainDb, settings.targetRmsDb - levelDb)
                    )
                    var desiredGain = blockDesired
                    if agcBlockDesiredValid {
                        let ahead = blockDesired
                            + 0.25 * (blockDesired - agcBlockDesiredDb)
                        desiredGain = min(
                            settings.maxGainDb,
                            max(settings.minGainDb, ahead)
                        )
                    }
                    agcBlockDesiredDb = blockDesired
                    agcBlockDesiredValid = true
                    let coefficient = desiredGain < agcGainDb
                        ? agcAttackBlock
                        : agcReleaseBlock
                    agcGainDb = coefficient * agcGainDb
                        + (1 - coefficient) * desiredGain
                    agcMultTarget = pow(10, agcGainDb / 20)
                    agcMultStep = (agcMultTarget - agcMult) * blockScale
                    agcBlockRemaining = AudioProcessor.gainBlockSamples
                }
                // Linear interpolation inside the block; the last sample lands
                // exactly on the block target.
                if agcBlockRemaining == 1 {
                    agcMult = agcMultTarget
                } else {
                    agcMult += agcMultStep
                }
                agcBlockRemaining -= 1
            }
        }
        // Gate closed with no ramp in flight: hold agcGainDb and its multiplier.
        x *= agcMult

        // Soft expander: attenuate the noise floor without chopping word tails.
        if gateApplies {
            if gateBlockRemaining <= 0 {
                let desiredGate: Float
                if levelDb < settings.gateThresholdDb {
                    desiredGate = max(
                        -40,
                        (levelDb - settings.gateThresholdDb)
                            * (settings.gateRatio - 1)
                    )
                } else {
                    desiredGate = 0
                }
                let coefficient = desiredGate > gateGainDb
                    ? gateOpenBlock
                    : gateCloseBlock
                gateGainDb = coefficient * gateGainDb
                    + (1 - coefficient) * desiredGate
                gateMultTarget = pow(10, gateGainDb / 20)
                gateMultStep = (gateMultTarget - gateMult) * blockScale
                gateBlockRemaining = AudioProcessor.gainBlockSamples
            }
            if gateBlockRemaining == 1 {
                gateMult = gateMultTarget
            } else {
                gateMult += gateMultStep
            }
            gateBlockRemaining -= 1
            x *= gateMult
        } else {
            // No expander for this profile: smoothly release any attenuation
            // carried over from a gated profile back to 0 dB / unity gain so
            // entering `.close` never clicks and later leaving `.close` for
            // `.shirt`/`.far` cannot replay a stale negative `gateGainDb`.
            if gateGainDb < -0.01 || gateBlockRemaining > 0 {
                if gateBlockRemaining <= 0 {
                    gateGainDb = gateOpenBlock * gateGainDb
                    if gateGainDb >= -0.01 {
                        gateGainDb = 0
                        gateMultTarget = 1
                    } else {
                        gateMultTarget = pow(10, gateGainDb / 20)
                    }
                    gateMultStep = (gateMultTarget - gateMult) * blockScale
                    gateBlockRemaining = AudioProcessor.gainBlockSamples
                }
                if gateBlockRemaining == 1 {
                    gateMult = gateMultTarget
                } else {
                    gateMult += gateMultStep
                }
                gateBlockRemaining -= 1
                x *= gateMult
            } else if gateGainDb != 0 || gateMult != 1 {
                gateGainDb = 0
                gateMult = 1
                gateMultTarget = 1
                gateMultStep = 0
                gateBlockRemaining = 0
            }
        }

        // Lookahead peak limiter. The envelope reacts instantly to peaks while
        // the signal itself is delayed by 2 ms, so gain reduction is already in
        // place when the transient reaches the output. Per sample, against the
        // precomputed linear threshold.
        let magnitude = abs(x)
        limiterEnv = max(magnitude, limiterEnv * limiterRelease)
        let desiredLimiterGain = limiterEnv > limiterThreshold
            ? limiterThreshold / limiterEnv
            : 1
        if desiredLimiterGain < limiterGain {
            // Do not step the gain in one sample; spread the reduction across
            // the 2 ms lookahead window to avoid a click of its own.
            limiterGain = limiterAttack * limiterGain
                + (1 - limiterAttack) * desiredLimiterGain
        } else {
            limiterGain += (desiredLimiterGain - limiterGain) * (1 - limiterRelease)
        }

        let delayed = delayLine[delayIndex]
        delayLine[delayIndex] = x
        delayIndex += 1
        if delayIndex >= lookahead {
            delayIndex = 0
        }
        return delayed * limiterGain
    }

    private static func coeff(seconds: Float, sampleRate: Float) -> Float {
        exp(-1.0 / (seconds * sampleRate))
    }

    /// One block's worth of a one-pole coefficient: `coeff^block`.
    private static func blockCoeff(
        seconds: Float,
        sampleRate: Float,
        block: Float
    ) -> Float {
        pow(coeff(seconds: seconds, sampleRate: sampleRate), block)
    }
}

/// Direct-form II transposed biquad. States intentionally survive coefficient
/// changes so switching profiles while recording does not reset the DC state.
private struct Biquad {
    private var b0: Float = 1
    private var b1: Float = 0
    private var b2: Float = 0
    private var a1: Float = 0
    private var a2: Float = 0
    private var z1: Float = 0
    private var z2: Float = 0

    mutating func setBypass() {
        b0 = 1
        b1 = 0
        b2 = 0
        a1 = 0
        a2 = 0
        z1 = 0
        z2 = 0
    }

    mutating func setHighPass(
        sampleRate: Float,
        cutoff: Float,
        q: Float = 0.70710678
    ) {
        let w0 = 2 * Float.pi * cutoff / sampleRate
        let cosw = cos(w0)
        let alpha = sin(w0) / (2 * q)
        let a0 = 1 + alpha
        b0 = ((1 + cosw) / 2) / a0
        b1 = -(1 + cosw) / a0
        b2 = b0
        a1 = (-2 * cosw) / a0
        a2 = (1 - alpha) / a0
    }

    mutating func setHighShelf(
        sampleRate: Float,
        frequency: Float,
        gainDb: Float
    ) {
        let a = pow(10, gainDb / 40)
        let w0 = 2 * Float.pi * frequency / sampleRate
        let cosw = cos(w0)
        let sinw = sin(w0)
        let alpha = sinw / 2 * sqrt(2)
        let sqrtA = sqrt(a)

        let a0 = (a + 1) - (a - 1) * cosw + 2 * sqrtA * alpha
        b0 = a * ((a + 1) + (a - 1) * cosw + 2 * sqrtA * alpha) / a0
        b1 = -2 * a * ((a - 1) + (a + 1) * cosw) / a0
        b2 = a * ((a + 1) + (a - 1) * cosw - 2 * sqrtA * alpha) / a0
        a1 = 2 * ((a - 1) - (a + 1) * cosw) / a0
        a2 = ((a + 1) - (a - 1) * cosw - 2 * sqrtA * alpha) / a0
    }

    /// Clear only the delay memories; coefficients stay valid for the
    /// currently selected profile.
    mutating func resetState() {
        z1 = 0
        z2 = 0
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}
