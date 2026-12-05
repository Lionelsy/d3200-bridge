import Foundation

/// Streaming linear-interpolation resampler used to keep the bridge's output
/// queue bounded.
///
/// The D3200 realtime stream and the Mac output device are driven by different
/// crystals. Measured here: the app delivers 48,003 Hz worth of PCM while the
/// device renders exactly 48,000 Hz, so the player queue grows ~63 ppm (about
/// 0.23 s per hour) even when nothing else goes wrong. Bigger deficits come
/// from engine reconfiguration or CPU stalls and used to stay queued forever.
///
/// `step` is input samples consumed per output sample: 1.000063 matches the
/// measured clock difference, values above 1 drain a queue, values below 1 let
/// it fill. ±0.2 % at 48 kHz is a few cents of pitch, inaudible for speech.
final class DriftResampler {
    private var pending: [Double] = []
    /// Trailing byte of an unaligned chunk, carried to the next call.
    private var pendingOdd: UInt8?
    private var position: Double = 0

    /// Input samples consumed per output sample (1.0 = no rate change).
    var step: Double = 1.0

    func reset() {
        pending.removeAll(keepingCapacity: true)
        pendingOdd = nil
        position = 0
        step = 1.0
    }

    /// Resample interleaved mono PCM16. Returns the converted bytes.
    func process(_ input: Data, step: Double) -> Data {
        var bytes = Data()
        if let odd = pendingOdd {
            bytes.append(odd)
            pendingOdd = nil
        }
        bytes.append(input)
        if bytes.count % 2 == 1 {
            pendingOdd = bytes.removeLast()
        }

        let count = bytes.count / 2
        guard count > 0 else { return Data() }
        self.step = min(1.02, max(0.98, step))

        pending.reserveCapacity(pending.count + count)
        bytes.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                pending.append(Double(samples[i]))
            }
        }

        // Worst case step = 0.98 produces ~2 % more output than input.
        var out = [Int16]()
        out.reserveCapacity(count + 8)
        while true {
            let index = Int(position)
            if index + 1 >= pending.count { break }
            let fraction = position - Double(index)
            let value = pending[index]
                + (pending[index + 1] - pending[index]) * fraction
            out.append(Int16(max(-32768, min(32767, value.rounded()))))
            position += self.step
        }

        let consumed = Int(position)
        if consumed > 0 {
            pending.removeFirst(consumed)
            position -= Double(consumed)
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
