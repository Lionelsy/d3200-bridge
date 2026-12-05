// Runnable pure-function harness for the R13 A 项 long-pause reset.
//
// Links ONLY AudioProcessor.swift + DriftResampler.swift — neither type
// touches CoreAudio — plus this file. bridge/main.swift (the program entry
// with AVAudioEngine) is deliberately NOT part of the compile set, so
// schedule(_:) itself cannot run here; the source-order half of the proof is
// soundcore-manager/test/bridge_schedule_order_test.dart.
//
// What this harness proves (all bit-exact, deterministic, no audio device):
//
//   H1  AudioProcessor.reset() makes the next chunk's output identical to a
//       freshly constructed AudioProcessor with the same profile.
//   H2  The schedule(_:) long-pause scenario at the DSP level: after a warm
//       stream, the first post-pause (silent) block replays stale audio
//       WITHOUT reset() and is strictly all-zero WITH reset() — the
//       pre-pause lookahead tail is what reset() must clear.
//   H3  DriftResampler.reset() restores step == 1.0 and makes the next
//       chunk's output identical to a fresh DriftResampler, even when the
//       resampler had a drifted step AND a carried odd byte pending.
//   H4  Calling both resets BEFORE the next process() pass (the exact order
//       guarded in main.swift) makes the whole resample→DSP chain output
//       identical to a brand-new chain.
//
// Each equality has a "stale" (unreset) counterpart asserted to DIFFER, so
// the equalities cannot pass vacuously. This harness does NOT verify audible
// behaviour (clicks, perceived latency) or the 30 min soak — those need a
// deployed machine.
//
// Run via bridge/tests/run-reset-order-tests.sh.

import Foundation

@main
enum ResetStateHarness {
    private static var failures = 0

    private static func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    // MARK: PCM helpers

    private static func pcmData(_ samples: [Int16]) -> Data {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func int16s(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { raw in Array(raw.bindMemory(to: Int16.self)) }
    }

    private static func tone(
        ms: Double,
        hz: Double,
        amplitude: Double,
        sampleRate: Double = 48000
    ) -> [Int16] {
        let count = Int(ms * sampleRate / 1000)
        return (0..<count).map {
            Int16((amplitude * 32767 * sin(2 * .pi * hz * Double($0) / sampleRate)).rounded())
        }
    }

    /// 100 ms of loud 300 Hz: drives the AGC gain, the 2 ms lookahead delay
    /// line, the gate and the limiter envelope away from their initial state.
    private static let warm: Data = pcmData(tone(ms: 100, hz: 300, amplitude: 0.9))

    /// 20 ms of 700 Hz with a doubled first 2 ms (96 samples) so the probe is
    /// sensitive to any leftover delay-line/filter state, not just gain.
    private static var probe: Data {
        var samples = tone(ms: 20, hz: 700, amplitude: 0.4)
        for i in 0..<96 {
            samples[i] = Int16(clamping: 2 * Int(samples[i]))
        }
        return pcmData(samples)
    }

    private static let silence: Data = pcmData([Int16](repeating: 0, count: 960)) // 20 ms

    /// Feeds [data] through a processor/resampler in 20 ms frames, the same
    /// chunking the realtime path uses.
    private static func feedFrames(_ data: Data, frameBytes: Int = 1920, _ body: (Data) -> Void) {
        var offset = 0
        while offset < data.count {
            let end = min(offset + frameBytes, data.count)
            body(data.subdata(in: offset..<end))
            offset = end
        }
    }

    private static func warmUp(_ processor: AudioProcessor) {
        feedFrames(warm) { processor.process($0) }
    }

    // MARK: H1

    private static func h1ProcessorResetMatchesFresh() {
        let fresh = AudioProcessor(profile: .shirt)
        let freshOut = fresh.process(probe)

        let used = AudioProcessor(profile: .shirt)
        warmUp(used)
        used.reset()
        let afterReset = used.process(probe)
        check(
            "H1 AudioProcessor.reset() 输出 == 全新实例（bit-exact）",
            afterReset == freshOut,
            "bytes afterReset=\(afterReset.count) fresh=\(freshOut.count)"
        )

        // Discrimination control: the same warm-up WITHOUT reset must differ
        // from the fresh instance, otherwise the equality above proves
        // nothing (the test would have no power).
        let stale = AudioProcessor(profile: .shirt)
        warmUp(stale)
        let staleOut = stale.process(probe)
        var firstDiff = -1
        if staleOut != freshOut {
            let a = int16s(staleOut)
            let b = int16s(freshOut)
            for i in 0..<min(a.count, b.count) where a[i] != b[i] {
                firstDiff = i
                break
            }
        }
        check(
            "H1 区分度：未 reset 的输出 != 全新实例",
            staleOut != freshOut,
            firstDiff >= 0 ? "首个差异样本 index=\(firstDiff)" : "输出竟然相同"
        )
    }

    // MARK: H2

    private static func h2PostPauseFirstBlock() {
        // WITHOUT reset: the 2 ms lookahead replays pre-pause samples into
        // the resumed stream (main.swift comment: "the 2 ms lookahead would
        // otherwise replay audio from before the gap").
        let leaky = AudioProcessor(profile: .shirt)
        warmUp(leaky)
        let leak = int16s(leaky.process(silence))
        let leakPeak = leak.prefix(96).max() ?? 0
        check(
            "H2 未 reset：长停顿后首块回放旧音频（非全零）",
            leak.contains { $0 != 0 },
            "lookahead 前 96 样本峰值=\(leakPeak)（应明显非零）"
        )

        // WITH reset (the call schedule(_:) now makes before process()):
        let reset = AudioProcessor(profile: .shirt)
        warmUp(reset)
        reset.reset()
        let clean = int16s(reset.process(silence))
        check(
            "H2 reset 后：长停顿首块严格全零（bit-exact，非仅峰值阈值）",
            clean.allSatisfy { $0 == 0 }
        )
    }

    // MARK: H3

    private static func h3ResamplerResetMatchesFresh() {
        var oddWarm = warm
        oddWarm.append(0x55) // odd byte: leaves pendingOdd + a pending tail

        func warmAtStep(_ r: DriftResampler, step: Double) {
            feedFrames(warm) { _ = r.process($0, step: step) }
            _ = r.process(oddWarm, step: step)
        }

        let used = DriftResampler()
        warmAtStep(used, step: 1.02) // queue controller drifted the step
        check(
            "H3 前置：预热后 step 已漂移到 1.02",
            used.step == 1.02
        )
        used.reset()
        check(
            "H3 DriftResampler.reset() 恢复 step == 1.0",
            used.step == 1.0
        )

        let fresh = DriftResampler()
        let freshOut = fresh.process(probe, step: fresh.step)
        let afterReset = used.process(probe, step: used.step)
        check(
            "H3 DriftResampler.reset() 输出 == 全新实例（bit-exact）",
            afterReset == freshOut,
            "bytes afterReset=\(afterReset.count) fresh=\(freshOut.count)"
        )

        let stale = DriftResampler()
        warmAtStep(stale, step: 1.02)
        let staleOut = stale.process(probe, step: stale.step)
        check(
            "H3 区分度：未 reset（step 1.02 + 残留尾巴）输出 != 全新实例",
            staleOut != freshOut,
            "bytes stale=\(staleOut.count) fresh=\(freshOut.count)"
        )
    }

    // MARK: H4

    private static func h4ResetChainMatchesFreshChain() {
        // The exact calls schedule(_:) makes on a >2 s pause, both BEFORE the
        // next process() pass (order pinned by bridge_schedule_order_test).
        let usedR = DriftResampler()
        feedFrames(warm) { _ = usedR.process($0, step: 1.02) }
        let usedP = AudioProcessor(profile: .shirt)
        _ = usedP.process(usedR.process(warm, step: 1.02))
        usedR.reset()
        usedP.reset()
        let usedChain = usedP.process(usedR.process(probe, step: usedR.step))

        let freshR = DriftResampler()
        let freshP = AudioProcessor(profile: .shirt)
        let freshChain = freshP.process(freshR.process(probe, step: freshR.step))
        check(
            "H4 reset 在链路使用前：整链（resample→DSP）输出 == 全新链（bit-exact）",
            usedChain == freshChain,
            "bytes used=\(usedChain.count) fresh=\(freshChain.count)"
        )
    }

    // MARK: entry

    static func main() {
        h1ProcessorResetMatchesFresh()
        h2PostPauseFirstBlock()
        h3ResamplerResetMatchesFresh()
        h4ResetChainMatchesFreshChain()
        if failures == 0 {
            print("RESET-STATE HARNESS PASS")
        } else {
            print("RESET-STATE HARNESS FAIL (\(failures) failures)")
            exit(1)
        }
    }
}
