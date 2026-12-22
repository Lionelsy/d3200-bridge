import Darwin
import Foundation

enum PCM2TextCLI {
    static func run(
        arguments: [String],
        stdinFD: Int32 = STDIN_FILENO,
        stdoutFD: Int32 = STDOUT_FILENO,
        backendFactory: () throws -> any TranscriptionBackend
    ) -> Int32 {
        resetProcessState()
        let parsed = parseArguments(arguments)
        switch parsed {
        case .help:
            _ = writeAll(fd: stdoutFD, usageText())
            return 0
        case .error(let message):
            logFailed(message)
            return 2
        case .ok(let options):
            let token: String
            switch readTokenLine(fd: stdinFD) {
            case .success(let value):
                token = value
            case .failure(let error):
                logFailed(error.message)
                return 2
            }
            _ = Darwin.close(stdinFD)
            installSignalHandlers()
            logMarker("starting")

            let backend: any TranscriptionBackend
            do {
                backend = try backendFactory()
            } catch {
                logFailed(backendLoadReason(error))
                return 1
            }
            return runServer(options: options, token: token, backend: backend)
        }
    }
}
