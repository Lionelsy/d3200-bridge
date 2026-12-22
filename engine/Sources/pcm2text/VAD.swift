import Foundation

struct VadConfig: Sendable, Equatable {
    var sampleRate: Int = 16000
    var frameMs: Int = 20
    var rmsThreshold: Float = 0.01
    var minGapMs: Int = 200
    var minIslandMs: Int = 100
    var hangoverMs: Int = 100
    var splitThresholdMs: Int64 = 600000
    var maxChunkMs: Int = 180000
    var splitWindowMs: Int = 2000
}

struct AudioChunk: Sendable, Equatable {
    var start: Int
    var count: Int
}

struct VadResult: Sendable, Equatable {
    var applied: Bool = false
    var durationMs: Int64 = 0
    var chunks: [AudioChunk] = []
}

private struct VadRegion {
    var start: Int
    var end: Int
}

func splitAudio(_ pcm: [Float], config: VadConfig = VadConfig()) -> VadResult {
    var result = VadResult()
    let total = pcm.count
    guard config.sampleRate > 0 && config.frameMs > 0 else {
        return result
    }
    result.durationMs = Int64(
        (UInt64(total) * 1000) / UInt64(config.sampleRate)
    )
    if total == 0 {
        return result
    }
    if result.durationMs <= config.splitThresholdMs {
        result.applied = false
        result.chunks.append(AudioChunk(start: 0, count: total))
        return result
    }
    result.applied = true

    let frame = config.sampleRate * config.frameMs / 1000
    if frame == 0 {
        result.chunks.append(AudioChunk(start: 0, count: total))
        return result
    }
    let frameCount = (total + frame - 1) / frame
    var rms = [Double](repeating: 0, count: frameCount)
    var active = [Bool](repeating: false, count: frameCount)
    for f in 0..<frameCount {
        let begin = f * frame
        let len = min(frame, total - begin)
        var sum = 0.0
        for index in 0..<len {
            let value = Double(pcm[begin + index])
            sum += value * value
        }
        let value = len > 0 ? sqrt(sum / Double(len)) : 0.0
        rms[f] = value
        active[f] = value >= Double(config.rmsThreshold)
    }

    let msPerFrame = config.frameMs

    let minGapFrames = max(0, config.minGapMs) / msPerFrame
    var i = 0
    while i < frameCount {
        if active[i] {
            i += 1
            continue
        }
        let gapStart = i
        while i < frameCount && !active[i] {
            i += 1
        }
        let gapEnd = i
        let hasLeft = gapStart > 0 && active[gapStart - 1]
        let hasRight = gapEnd < frameCount && active[gapEnd]
        if hasLeft && hasRight && (gapEnd - gapStart) <= minGapFrames {
            for k in gapStart..<gapEnd {
                active[k] = true
            }
        }
    }

    let minIslandFrames = max(0, config.minIslandMs) / msPerFrame
    i = 0
    while i < frameCount {
        if !active[i] {
            i += 1
            continue
        }
        let runStart = i
        while i < frameCount && active[i] {
            i += 1
        }
        if minIslandFrames > 0 && (i - runStart) < minIslandFrames {
            for k in runStart..<i {
                active[k] = false
            }
        }
    }

    let hangoverFrames = max(0, config.hangoverMs) / msPerFrame
    var regions: [VadRegion] = []
    i = 0
    while i < frameCount {
        if !active[i] {
            i += 1
            continue
        }
        let runStart = i
        while i < frameCount && active[i] {
            i += 1
        }
        let extStart = runStart > hangoverFrames ? runStart - hangoverFrames : 0
        let extEnd = min(frameCount, i + hangoverFrames)
        let start = extStart * frame
        let end = min(total, extEnd * frame)
        if end <= start {
            continue
        }
        if !regions.isEmpty && start <= regions[regions.count - 1].end {
            regions[regions.count - 1].end = max(regions[regions.count - 1].end, end)
        } else {
            regions.append(VadRegion(start: start, end: end))
        }
    }
    if regions.isEmpty {
        return result
    }

    let maxChunkMs = max(1, config.maxChunkMs)
    let maxSamples = maxChunkMs * config.sampleRate / 1000
    let splitWindowSamples = max(0, config.splitWindowMs) * config.sampleRate / 1000

    var refined: [VadRegion] = []
    refined.reserveCapacity(regions.count)
    for region in regions {
        var current = region
        while current.end - current.start > maxSamples {
            let target = current.start + maxSamples
            var windowStart = target > splitWindowSamples ? target - splitWindowSamples : 0
            if windowStart < current.start {
                windowStart = current.start
            }
            let firstFrame = windowStart / frame
            var limitFrame = target / frame
            if limitFrame > frameCount {
                limitFrame = frameCount
            }
            var found = false
            var bestFrame = 0
            var bestRMS = 0.0
            if firstFrame < limitFrame {
                for f in firstFrame..<limitFrame {
                    let cutSample = f * frame
                    if cutSample <= current.start || cutSample >= current.end {
                        continue
                    }
                    if cutSample > target {
                        break
                    }
                    if !found || rms[f] < bestRMS {
                        bestRMS = rms[f]
                        bestFrame = f
                        found = true
                    }
                }
            }
            var cut = 0
            if found {
                cut = bestFrame * frame
            }
            if cut <= current.start || cut >= current.end || cut - current.start > maxSamples {
                cut = target
                if cut >= current.end {
                    cut = current.start + (current.end - current.start) / 2
                }
            }
            if cut <= current.start {
                break
            }
            refined.append(VadRegion(start: current.start, end: cut))
            current.start = cut
        }
        if current.end > current.start {
            refined.append(current)
        }
    }

    var index = 0
    while index < refined.count {
        let chunkStart = refined[index].start
        var j = index
        while j + 1 < refined.count && refined[j + 1].end - chunkStart <= maxSamples {
            j += 1
        }
        var chunkEnd = 0
        if j + 1 < refined.count {
            let currentEnd = refined[j].end
            var nextStart = refined[j + 1].start
            if nextStart < currentEnd {
                nextStart = currentEnd
            }
            chunkEnd = currentEnd + (nextStart - currentEnd) / 2
            let cap = chunkStart + maxSamples
            if chunkEnd > cap {
                chunkEnd = cap
            }
            if chunkEnd > nextStart {
                chunkEnd = nextStart
            }
            if chunkEnd < currentEnd {
                chunkEnd = currentEnd
            }
        } else {
            chunkEnd = refined[j].end
        }
        if chunkEnd > total {
            chunkEnd = total
        }
        if chunkEnd > chunkStart {
            result.chunks.append(AudioChunk(start: chunkStart, count: chunkEnd - chunkStart))
        }
        index = j + 1
    }
    return result
}
