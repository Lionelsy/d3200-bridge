// Offline benchmark for the bridge asynchronous log queue.
//
// Compiled together with the declarations extracted verbatim from the
// combined bridge sources by extract_log_queue.py. Stderr is redirected to a
// private file under the explicitly provided D3200_BENCH_TMP directory (the
// system temporary directory APIs do not follow TMPDIR on macOS), and the
// file is removed again before the program exits.

import Foundation
import Dispatch

// ---------------------------------------------------------------------------
// Regression thresholds.
//
// Reference median was measured on Apple Silicon arm64 with `swiftc -O` on
// 2026-12-16: 560,916 lines/s. Each sample is timed end to end and includes
// the POSIX write(2) calls that drain the queue, so throughput follows
// machine speed and concurrent load: the same machine measured about 90,000
// lines/s with 8 busy processes and 35,000-60,000 with every core occupied.
// Each sample therefore also writes the same lines straight through
// writeStderrLine() to calibrate a direct write baseline on the current
// machine and load; the queued path must stay within 5x of that baseline. A
// low absolute floor guards against a collapse shared by both paths.
// ---------------------------------------------------------------------------

// Queued throughput must be at least direct write throughput / 5. The direct
// write baseline is roughly the idle reference queue speed, so this keeps the
// 5x regression margin independent of machine speed and load.
let logQueueMaxSlowdownVersusDirectWrite = 5.0
// Absolute backstop: 560,916 lines/s reference / ~56. Loaded-machine medians
// stayed at or above ~47,000 lines/s even with every core busy.
let logQueueMinLinesPerSec = 10000.0

func failureLine(_ message: String) -> String {
    return "BENCH FAIL \(message)\n"
}

func formatNumber(_ value: Double) -> String {
    if !value.isFinite {
        return "nan"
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

func writeStderr(_ line: String) {
    FileHandle.standardError.write(Data(line.utf8))
}

@main
struct LogQueueBenchMain {
    static func main() {
        _ = signal(SIGPIPE, SIG_IGN)

        guard
            let tmpDir = ProcessInfo.processInfo.environment["D3200_BENCH_TMP"],
            !tmpDir.isEmpty
        else {
            writeStderr(failureLine("D3200_BENCH_TMP is not set"))
            exit(2)
        }
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: tmpDir,
                isDirectory: &isDirectory
            ),
            isDirectory.boolValue
        else {
            writeStderr(
                failureLine("D3200_BENCH_TMP is not a directory: \(tmpDir)")
            )
            exit(2)
        }

        let logPath = tmpDir + "/log-queue-\(getpid()).txt"
        let savedStderr = dup(STDERR_FILENO)
        if savedStderr < 0 {
            writeStderr(failureLine("dup(stderr) failed"))
            exit(1)
        }
        let logFd = open(logPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if logFd < 0 {
            close(savedStderr)
            writeStderr(failureLine("cannot open temporary log file \(logPath)"))
            exit(1)
        }
        if dup2(logFd, STDERR_FILENO) < 0 {
            close(logFd)
            close(savedStderr)
            unlink(logPath)
            writeStderr(failureLine("dup2(stderr) failed"))
            exit(1)
        }
        close(logFd)

        let sampleCount = 9
        let lineCount = min(512, LogBackpressure.maxPending / 2)
        var lines = [String]()
        lines.reserveCapacity(lineCount)
        for index in 0..<lineCount {
            lines.append(
                "bench log line \(index) payload "
                    + "0123456789abcdef0123456789abcdef0123456789abcdef"
            )
        }

        var failures = [String]()
        var values = [Double]()
        var directValues = [Double]()
        for _ in 0..<sampleCount {
            let start = DispatchTime.now().uptimeNanoseconds
            for line in lines {
                writeLog(line)
            }
            flushLogs()
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            if logBackpressure.dropped != 0 {
                failures.append(
                    "log queue dropped \(logBackpressure.dropped) line(s)"
                )
                break
            }
            if logBackpressure.pending != 0 {
                failures.append(
                    "log queue still has \(logBackpressure.pending) pending "
                        + "line(s) after flush"
                )
                break
            }
            let seconds = Double(elapsed) / 1_000_000_000.0
            if seconds <= 0 {
                failures.append("non-positive elapsed time")
                break
            }
            values.append(Double(lines.count) / seconds)

            let directStart = DispatchTime.now().uptimeNanoseconds
            for line in lines {
                writeStderrLine(line)
            }
            let directElapsed =
                DispatchTime.now().uptimeNanoseconds - directStart
            let directSeconds = Double(directElapsed) / 1_000_000_000.0
            if directSeconds <= 0 {
                failures.append("non-positive direct write elapsed time")
                break
            }
            directValues.append(Double(lines.count) / directSeconds)
        }

        // Restore stderr and remove the temporary log file before reporting.
        if dup2(savedStderr, STDERR_FILENO) < 0 {
            failures.append("failed to restore stderr")
        }
        close(savedStderr)
        if unlink(logPath) != 0 {
            failures.append("failed to unlink temporary log file")
        }
        if FileManager.default.fileExists(atPath: logPath) {
            failures.append("temporary log file still exists after unlink")
        }
        if failures.isEmpty
            && (values.count != sampleCount
                || directValues.count != sampleCount)
        {
            failures.append(
                "expected \(sampleCount) samples, got \(values.count) queued "
                    + "and \(directValues.count) direct"
            )
        }
        if !failures.isEmpty {
            for failure in failures {
                writeStderr(failureLine(failure))
            }
            exit(1)
        }

        let measuredMedian = median(values)
        let measuredP95 = p95(values)
        let directMedian = median(directValues)
        if !measuredMedian.isFinite || !measuredP95.isFinite
            || !directMedian.isFinite || directMedian <= 0
        {
            writeStderr(
                failureLine("log_queue_lines_per_sec non-finite result")
            )
            exit(1)
        }
        print(
            jsonLine(
                name: "log_queue_lines_per_sec",
                samples: sampleCount,
                median: measuredMedian,
                p95: measuredP95,
                unit: "lines/s"
            )
        )
        if measuredMedian < logQueueMinLinesPerSec {
            writeStderr(
                failureLine(
                    "log_queue_lines_per_sec median="
                        + "\(formatNumber(measuredMedian)) lines/s < min="
                        + "\(formatNumber(logQueueMinLinesPerSec))"
                )
            )
            exit(1)
        }
        let slowdownText =
            formatNumber(logQueueMaxSlowdownVersusDirectWrite)
        let directWriteFloor =
            directMedian / logQueueMaxSlowdownVersusDirectWrite
        if measuredMedian < directWriteFloor {
            writeStderr(
                failureLine(
                    "log_queue_lines_per_sec median="
                        + "\(formatNumber(measuredMedian)) lines/s < "
                        + "direct-write floor="
                        + "\(formatNumber(directWriteFloor)) (direct median="
                        + "\(formatNumber(directMedian)) / "
                        + "\(slowdownText)))"
                )
            )
            exit(1)
        }
    }
}
