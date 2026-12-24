// Entry point for the offline Swift pcm2text test harness.
//
// Two modes:
//   pcm2text-tests serve <pcm2text arguments...>
//       Runs the production PCM2TextCLI with the weight-free FakeBackend and
//       exits with its status. This is the child process used for HTTP,
//       signal, parent-pid and idle-timeout tests.
//   pcm2text-tests [name-filter]
//       Runs the offline test suite in-process and exits non-zero on failure.

import Darwin
import Foundation

private struct TestEntry {
    var name: String
    var body: () throws -> Void
}

@main
struct TestMain {
    static func main() {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "serve" {
            let code = PCM2TextCLI.run(
                arguments: ["pcm2text"] + Array(arguments.dropFirst()),
                backendFactory: { FakeBackend() }
            )
            Darwin.exit(code)
        }

        let filter = arguments.first { !$0.hasPrefix("-") }
        let tests: [TestEntry] = [
            TestEntry(name: "argument parsing", body: testArgumentParsing),
            TestEntry(name: "token stdin validation", body: testTokenStdinValidation),
            TestEntry(name: "WAV parser", body: testWAVParser),
            TestEntry(name: "VAD unit", body: testVAD),
            TestEntry(name: "timed segments unit", body: testTimedSegments),
            TestEntry(name: "multipart parser", body: testMultipart),
            TestEntry(name: "model config", body: testModelConfig),
            TestEntry(name: "language mapper", body: testLanguageMapper),
            TestEntry(name: "punctuation", body: testPunctuation),
            TestEntry(name: "idle state and guard", body: testIdleStateAndGuard),
            TestEntry(name: "protocol helpers", body: testProtocolHelpers),
            TestEntry(name: "inference scheduler", body: testInferenceScheduler),
            TestEntry(name: "source offline contract", body: testSourceOfflineContract),
            TestEntry(name: "CLI help and validation process", body: testHelpAndCLIValidationProcess),
            TestEntry(name: "token stdin process", body: testTokenStdinProcess),
            TestEntry(name: "model load failures", body: testModelLoadFailures),
            TestEntry(name: "startup markers and model-loaded", body: testStartupMarkersAndModelLoaded),
            TestEntry(name: "loading and warmup 503", body: testLoadingAndWarmup503),
            TestEntry(name: "health auth and routing", body: testHealthAuthAndRouting),
            TestEntry(name: "inference language and context", body: testInferenceLanguageAndContext),
            TestEntry(name: "punctuation integration", body: testPunctuationIntegration),
            TestEntry(name: "multipart and WAV integration", body: testMultipartAndWAVIntegration),
            TestEntry(name: "raw protocol and limits", body: testRawProtocolAndLimits),
            TestEntry(name: "backend failure and partial", body: testBackendFailureAndPartial),
            TestEntry(name: "server concurrency and large response", body: testServerConcurrencyAndLargeResponse),
            TestEntry(name: "inference scheduler integration", body: testInferenceSchedulerIntegration),
            TestEntry(name: "max seconds limit", body: testMaxSecondsLimit),
            TestEntry(name: "escaping no leak no files", body: testEscapingNoLeakNoFiles),
            TestEntry(name: "parent pid lifecycle", body: testParentPidLifecycle),
            TestEntry(name: "signal exit", body: testSignalExit),
            TestEntry(name: "idle timeout lifecycle", body: testIdleTimeoutLifecycle),
            TestEntry(name: "body timeout 408", body: testBodyTimeout408),
            TestEntry(name: "slow drip and stalled connections", body: testSlowDripAndStalledConnections),
            TestEntry(name: "VAD end to end", body: testVADEndToEnd),
            TestEntry(name: "timed inference integration", body: testTimedInferenceIntegration),
            TestEntry(name: "timed inference model max", body: testTimedInferenceModelMax),
            TestEntry(name: "runtime network isolation", body: testRuntimeNetworkIsolation),
        ]

        var selected: [TestEntry]
        if let filter = filter {
            selected = tests.filter { $0.name.localizedCaseInsensitiveContains(filter) }
            if selected.isEmpty {
                print("no tests match filter \(preview(filter))")
                Darwin.exit(2)
            }
        } else {
            selected = tests
        }

        let reporter = TestReporter.shared
        for entry in selected {
            reporter.begin(entry.name)
            do {
                try entry.body()
            } catch {
                CHECK(false, "unhandled error: \(error)")
            }
            _ = reporter.end()
        }
        let summary = reporter.summary()
        print(
            "pcm2text swift tests: \(summary.passed) passed, \(summary.failed) failed, "
                + "\(summary.checks) checks"
        )
        fflush(stdout)
        Darwin.exit(summary.failed == 0 && summary.passed == selected.count ? 0 : 1)
    }
}
