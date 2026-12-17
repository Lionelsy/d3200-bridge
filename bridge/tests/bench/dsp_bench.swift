// Offline benchmarks for the bridge DSP hot path.
//
// Compiled with AudioProcessor.swift, DriftResampler.swift and the allocation
// counter object from alloc_counter.c. It never imports AVFoundation or
// CoreAudio and never touches an audio device: all PCM is synthetic and stays
// in memory. One JSON object per benchmark is printed on stdout.

import Foundation
import Dispatch

@_silgen_name("bench_alloc_install") func bench_alloc_install() -> Int32
@_silgen_name("bench_alloc_uninstall") func bench_alloc_uninstall()
@_silgen_name("bench_alloc_reset") func bench_alloc_reset()
@_silgen_name("bench_alloc_begin") func bench_alloc_begin()
@_silgen_name("bench_alloc_end") func bench_alloc_end()
@_silgen_name("bench_alloc_count") func bench_alloc_count() -> Int64

// ---------------------------------------------------------------------------
// Regression thresholds.
//
// Reference medians were measured on Apple Silicon arm64 with `swiftc -O` on
// 2026-12-16. Each bound keeps a 5x margin over the measured reference so a
// different machine does not fail the gate while an order-of-magnitude
// regression still does.
// ---------------------------------------------------------------------------

// Reference median 0.1055 ns/sample (bypass path) -> 5x upper bound 0.53.
let dspOffMaxNsPerSample = 0.53
// Reference median 16.4770 ns/sample -> 5x upper bound 82.4.
let dspFarMaxNsPerSample = 82.4
// Reference median 15.0514 ns/sample -> 5x upper bound 75.3.
let dspShirtMaxNsPerSample = 75.3
// Reference median 14.4813 ns/sample -> 5x upper bound 72.4.
let dspCloseMaxNsPerSample = 72.4
// Reference median 9 allocations/block -> 5x upper bound 45.
let hotPathMaxAllocationsPerBlock = 45.0

let sampleRate = 48000
let totalSeconds = 4
let totalSamples = sampleRate * totalSeconds
let blockFrames = 960 // 20 ms at 48 kHz
let blockCount = totalSamples / blockFrames

func fail(_ message: String) -> Never {
    let line = "BENCH FAIL \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
    exit(1)
}

func formatNumber(_ value: Double) -> String {
    guard value.isFinite else {
        fail("non-finite measurement \(value)")
    }
    return String(
        format: "%.4f",
        locale: Locale(identifier: "en_US_POSIX"),
        value
    )
}

func jsonLine(
    name: String,
    samples: Int,
    median: Double,
    p95: Double,
    unit: String
) -> String {
    return "{\"name\":\"\(name)\",\"samples\":\(samples),"
        + "\"median\":\(formatNumber(median)),"
        + "\"p95\":\(formatNumber(p95)),\"unit\":\"\(unit)\"}"
}

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let count = sorted.count
    if count % 2 == 1 {
        return sorted[count / 2]
    }
    return (sorted[count / 2 - 1] + sorted[count / 2]) / 2.0
}

func p95(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let rank = (95 * sorted.count + 99) / 100 - 1
    let index = max(0, min(sorted.count - 1, rank))
    return sorted[index]
}

/// Deterministic 48 kHz mono PCM16: LCG noise plus 300 Hz and 700 Hz tones,
/// peaking around 0.5 full scale, split into 20 ms blocks.
func makeBlocks() -> [Data] {
    var pcm = [Int16](repeating: 0, count: totalSamples)
    var state: UInt32 = 0x1234_5678
    let twoPi = 2.0 * Double.pi
    for i in 0..<totalSamples {
        state = state &* 1_664_525 &+ 1_013_904_223
        let noise = (Double(state >> 8) / Double(0x00FF_FFFF)) * 2.0 - 1.0
        let t = Double(i) / Double(sampleRate)
        let tone =
            0.25 * sin(twoPi * 300.0 * t) + 0.15 * sin(twoPi * 700.0 * t)
        let value = max(-1.0, min(1.0, tone + 0.10 * noise))
        pcm[i] = Int16((value * 32767.0).rounded())
    }
    var blocks = [Data]()
    blocks.reserveCapacity(blockCount)
    pcm.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        for block in 0..<blockCount {
            let start = block * blockFrames
            var hasNonZero = false
            for i in 0..<blockFrames where base[start + i] != 0 {
                hasNonZero = true
                break
            }
            if !hasNonZero {
                fail("synthetic PCM block \(block) contains only zero samples")
            }
            let byteCount = blockFrames * MemoryLayout<Int16>.size
            blocks.append(
                Data(
                    bytes: base.advanced(by: start),
                    count: byteCount
                )
            )
        }
    }
    if blocks.count != blockCount {
        fail("expected \(blockCount) PCM blocks, got \(blocks.count)")
    }
    return blocks
}

func runDspBenchmark(
    profile: AudioProfile,
    name: String,
    maxNsPerSample: Double,
    blocks: [Data]
) -> String? {
    // Warm up for 100 ms (5 blocks of 20 ms) on a throwaway instance.
    do {
        let warm = AudioProcessor(profile: profile)
        var warmBytes = 0
        for index in 0..<5 {
            warmBytes += warm.process(blocks[index]).count
        }
        if warmBytes == 0 {
            fail("\(name): warm-up produced no output")
        }
    }
    var values = [Double]()
    let samples = 9
    let expectedBytes = totalSamples * MemoryLayout<Int16>.size
    for _ in 0..<samples {
        let processor = AudioProcessor(profile: profile)
        var checksum: UInt64 = 0
        var totalBytes = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for block in blocks {
            let output = processor.process(block)
            totalBytes += output.count
            output.withUnsafeBytes { raw in
                let words = raw.bindMemory(to: Int16.self)
                for i in 0..<words.count {
                    checksum = checksum &+ UInt64(bitPattern: Int64(words[i]))
                }
            }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        if totalBytes != expectedBytes {
            fail(
                "\(name): output byte count \(totalBytes) != \(expectedBytes)"
            )
        }
        if checksum == 0 {
            fail("\(name): output checksum is zero")
        }
        values.append(Double(elapsed) / Double(totalSamples))
    }
    let measuredMedian = median(values)
    let measuredP95 = p95(values)
    print(
        jsonLine(
            name: name,
            samples: samples,
            median: measuredMedian,
            p95: measuredP95,
            unit: "ns/sample"
        )
    )
    if measuredMedian > maxNsPerSample {
        return "\(name) median=\(formatNumber(measuredMedian)) ns/sample "
            + "> max=\(formatNumber(maxNsPerSample))"
    }
    return nil
}

func runHotPathAllocationBenchmark(failures: inout [String], blocks: [Data]) {
    if bench_alloc_install() == 0 {
        fail("allocation hook unavailable (malloc_logger slot missing)")
    }
    defer { bench_alloc_uninstall() }

    // Self-check: a known allocation must be observed, so a broken hook can
    // never report a fake zero.
    bench_alloc_reset()
    bench_alloc_begin()
    var probe = Data(count: 4096)
    probe[0] = 1
    probe[4095] = 2
    bench_alloc_end()
    let selfCount = bench_alloc_count()
    if selfCount < 1 || probe.count != 4096 {
        fail("allocation hook self-check count=\(selfCount), expected >= 1")
    }

    // Warm up both hot-path stages on a few blocks before counting.
    let processor = AudioProcessor(profile: .shirt)
    let resampler = DriftResampler()
    var sink: Int64 = 0
    for index in 0..<5 {
        let resampled = resampler.process(blocks[index], step: 1.0)
        let processed = processor.process(resampled)
        sink += Int64(processed.first ?? 0)
    }

    let sampleCount = 32
    var counts = [Double]()
    counts.reserveCapacity(sampleCount)
    for index in 0..<sampleCount {
        let block = blocks[5 + index]
        bench_alloc_begin()
        let resampled = resampler.process(block, step: 1.0)
        let processed = processor.process(resampled)
        bench_alloc_end()
        let count = bench_alloc_count()
        if processed.isEmpty || resampled.isEmpty {
            fail("hot_path_allocations_per_block: empty output at block \(index)")
        }
        sink += Int64(processed.first ?? 0)
        counts.append(Double(count))
    }
    if sink == Int64.min {
        fail("hot_path_allocations_per_block: impossible checksum")
    }

    let measuredMedian = median(counts)
    let measuredP95 = p95(counts)
    print(
        jsonLine(
            name: "hot_path_allocations_per_block",
            samples: sampleCount,
            median: measuredMedian,
            p95: measuredP95,
            unit: "allocations/block"
        )
    )
    if measuredMedian > hotPathMaxAllocationsPerBlock {
        failures.append(
            "hot_path_allocations_per_block median="
                + "\(formatNumber(measuredMedian)) allocations/block "
                + "> max=\(formatNumber(hotPathMaxAllocationsPerBlock))"
        )
    }
}

@main
struct DspBenchMain {
    static func main() {
        let blocks = makeBlocks()
        var failures = [String]()
        let profiles: [(AudioProfile, String, Double)] = [
            (.off, "dsp_off_ns_per_sample", dspOffMaxNsPerSample),
            (.far, "dsp_far_ns_per_sample", dspFarMaxNsPerSample),
            (.shirt, "dsp_shirt_ns_per_sample", dspShirtMaxNsPerSample),
            (.close, "dsp_close_ns_per_sample", dspCloseMaxNsPerSample),
        ]
        for (profile, name, bound) in profiles {
            if let failure = runDspBenchmark(
                profile: profile,
                name: name,
                maxNsPerSample: bound,
                blocks: blocks
            ) {
                failures.append(failure)
            }
        }
        runHotPathAllocationBenchmark(failures: &failures, blocks: blocks)
        if !failures.isEmpty {
            for failure in failures {
                FileHandle.standardError.write(
                    Data("BENCH FAIL \(failure)\n".utf8)
                )
            }
            exit(1)
        }
    }
}
