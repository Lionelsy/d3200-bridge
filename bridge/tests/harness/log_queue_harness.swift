// Offline harness for the bridge's asynchronous log queue and stderr writer.
//
// Compiled together with harness_support.swift and the declarations extracted
// from bridge/main.swift. Only Foundation and Darwin are linked: nothing here
// opens an audio device, touches CoreAudio, creates a network socket or runs
// the production helper.
//
// The SIGPIPE checks re-enter this same binary with `--epipe-child
// ignore|default`: the child builds its own pipe, closes the read end, points
// STDERR_FILENO at the write end and calls the production writeStderrLine.
// With SIGPIPE ignored the EPIPE write must merely return and the child must
// survive to print its marker on stdout; with the default disposition the
// child must die from SIGPIPE before reaching the marker.
//
// Run via bridge/tests/run-harness-extra-tests.sh.

import Foundation
import Darwin

@main
enum LogQueueHarness {
    // MARK: - stdout helper

    private static func writeStdout(_ s: String) {
        let bytes = Array(s.utf8)
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(
                    STDOUT_FILENO, base + offset, buffer.count - offset
                )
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

    // MARK: - SIGPIPE child mode

    private static func epipeChild(mode: String) -> Never {
        switch mode {
        case "ignore":
            _ = signal(SIGPIPE, SIG_IGN)
        case "default":
            _ = signal(SIGPIPE, SIG_DFL)
        default:
            writeStderrLine("log_queue_harness: invalid --epipe-child mode: \(mode)")
            exit(2)
        }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            writeStderrLine("log_queue_harness: pipe() failed")
            exit(2)
        }
        let readEnd = fds[0]
        let writeEnd = fds[1]
        _ = Darwin.close(readEnd)
        guard dup2(writeEnd, STDERR_FILENO) >= 0 else {
            _ = Darwin.close(writeEnd)
            writeStderrLine("log_queue_harness: dup2() failed")
            exit(2)
        }
        if writeEnd != STDERR_FILENO {
            _ = Darwin.close(writeEnd)
        }
        writeStderrLine("epipe probe line")
        writeStdout("child-survived\n")
        exit(0)
    }

    // MARK: - Child process driver

    private struct ChildResult {
        let reason: Process.TerminationReason
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private static var executableURL: URL {
        let arg0 = CommandLine.arguments[0]
        if arg0.hasPrefix("/") {
            return URL(fileURLWithPath: arg0)
        }
        if let url = Bundle.main.executableURL {
            return url
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(arg0)
    }

    private static func runChild(_ mode: String) -> ChildResult? {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["--epipe-child", mode]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            check("child process '\(mode)' launches", false, "\(error)")
            return nil
        }
        process.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return ChildResult(
            reason: process.terminationReason,
            status: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    // MARK: - LogBackpressure

    private static func backpressureCases() {
        expectEqual(
            "log backpressure bound is 1024 pending lines",
            LogBackpressure.maxPending, 1024
        )

        var bp = LogBackpressure()
        var admittedAll = true
        for _ in 0 ..< LogBackpressure.maxPending {
            if !bp.admit() {
                admittedAll = false
            }
        }
        check(
            "backpressure: exactly maxPending admits succeed",
            admittedAll && bp.pending == LogBackpressure.maxPending
                && bp.dropped == 0
        )
        check(
            "backpressure: the next admit is rejected and counted as dropped",
            !bp.admit() && bp.pending == LogBackpressure.maxPending
                && bp.dropped == 1
        )
        bp.finish()
        check(
            "backpressure: finish frees one pending slot",
            bp.pending == LogBackpressure.maxPending - 1
        )
        check(
            "backpressure: an admit after finish succeeds again",
            bp.admit() && bp.pending == LogBackpressure.maxPending
        )
        expectEqual(
            "backpressure: takeDropped reports the dropped line once",
            bp.takeDropped(), 1
        )
        expectEqual(
            "backpressure: takeDropped clears the counter",
            bp.takeDropped(), 0
        )

        var empty = LogBackpressure()
        empty.finish()
        empty.finish()
        check(
            "backpressure: finish on an empty queue never underflows",
            empty.pending == 0 && empty.dropped == 0
        )

        var flood = LogBackpressure()
        for _ in 0 ..< LogBackpressure.maxPending {
            _ = flood.admit()
        }
        var rejected = 0
        for _ in 0 ..< 100 {
            if !flood.admit() {
                rejected += 1
            }
        }
        check(
            "backpressure: a burst of 100 rejected lines is counted",
            rejected == 100 && flood.dropped == 100
                && flood.pending == LogBackpressure.maxPending
        )
        expectEqual(
            "backpressure: the 100-line drop burst is reported once",
            flood.takeDropped(), 100
        )
        expectEqual(
            "backpressure: the counter is zero after the burst report",
            flood.takeDropped(), 0
        )
    }

    // MARK: - shouldLogQueueLine

    private static func queueLogGateCases() {
        check(
            "queue log gate: exactly 10 s idle with zero backlog prints",
            shouldLogQueueLine(idleSeconds: 10.0, queueMs: 0)
        )
        check(
            "queue log gate: 10.001 s idle with zero backlog is suppressed",
            !shouldLogQueueLine(idleSeconds: 10.001, queueMs: 0)
        )
        check(
            "queue log gate: 10.001 s idle with a real backlog still prints",
            shouldLogQueueLine(idleSeconds: 10.001, queueMs: 40)
        )
    }

    // MARK: - Real writeLog + flushLogs

    private static func writeAndFlushCases() {
        let probe = "harness-log-queue-probe"
        writeLog(probe)
        flushLogs()
        logLock.lock()
        let pending = logBackpressure.pending
        let dropped = logBackpressure.dropped
        logLock.unlock()
        check(
            "write+flush: the asynchronous log queue drains to zero",
            pending == 0
        )
        check(
            "write+flush: the probe line is not counted as dropped",
            dropped == 0
        )
    }

    // MARK: - SIGPIPE re-entry checks

    private static func sigpipeCases() {
        if let ignored = runChild("ignore") {
            check(
                "SIGPIPE ignored: the child exits normally with status 0",
                ignored.reason == .exit && ignored.status == 0,
                "reason=\(ignored.reason) status=\(ignored.status)"
            )
            check(
                "SIGPIPE ignored: writeStderrLine survives EPIPE and the child continues",
                ignored.stdout.contains("child-survived"),
                "stdout=\(ignored.stdout.debugDescription)"
            )
        }
        if let dfl = runChild("default") {
            check(
                "SIGPIPE default: the child is terminated by SIGPIPE",
                dfl.reason == .uncaughtSignal && dfl.status == SIGPIPE,
                "reason=\(dfl.reason) status=\(dfl.status)"
            )
            check(
                "SIGPIPE default: the child never reaches the survived marker",
                dfl.stdout.isEmpty,
                "stdout=\(dfl.stdout.debugDescription)"
            )
        }
        if let invalid = runChild("bogus") {
            check(
                "SIGPIPE child: an invalid mode exits with status 2",
                invalid.reason == .exit && invalid.status == 2,
                "reason=\(invalid.reason) status=\(invalid.status)"
            )
        }
    }

    // MARK: - Entry point

    private static func main() {
        let args = CommandLine.arguments
        if args.count >= 2 && args[1] == "--epipe-child" {
            if args.count != 3 {
                writeStderrLine("log_queue_harness: --epipe-child requires a mode")
                exit(2)
            }
            epipeChild(mode: args[2])
        }
        if args.count > 1 {
            writeStderrLine("log_queue_harness: unexpected argument: \(args[1])")
            exit(2)
        }
        backpressureCases()
        queueLogGateCases()
        writeAndFlushCases()
        sigpipeCases()
        flushLogs()
        if harnessFailures == 0 && harnessChecks > 0 {
            print("LOG-QUEUE HARNESS PASS")
            exit(0)
        }
        print("LOG-QUEUE HARNESS FAILURES: \(harnessFailures) of \(harnessChecks)")
        exit(1)
    }
}
