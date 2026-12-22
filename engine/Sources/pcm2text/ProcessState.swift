import Darwin
import Foundation

nonisolated(unsafe) private var gPCM2TextShutdownRequested: Int32 = 0
nonisolated(unsafe) private var gPCM2TextSignalNumber: Int32 = 0
nonisolated(unsafe) private var gPCM2TextParentGone: Int32 = 0

func requestShutdown() {
    gPCM2TextShutdownRequested = 1
}

func isShutdownRequested() -> Bool {
    return gPCM2TextShutdownRequested != 0
}

func clearShutdownRequest() {
    gPCM2TextShutdownRequested = 0
}

func markParentGone() {
    gPCM2TextParentGone = 1
    gPCM2TextShutdownRequested = 1
}

func isParentGone() -> Bool {
    return gPCM2TextParentGone != 0
}

func setSignalNumber(_ number: Int32) {
    gPCM2TextSignalNumber = number
    gPCM2TextShutdownRequested = 1
}

func requestedSignalNumber() -> Int32 {
    return gPCM2TextSignalNumber
}

func resetProcessState() {
    gPCM2TextShutdownRequested = 0
    gPCM2TextSignalNumber = 0
    gPCM2TextParentGone = 0
}

private let pcm2textSignalHandler: @convention(c) (Int32) -> Void = { number in
    setSignalNumber(number)
}

func installSignalHandlers() {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = pcm2textSignalHandler
    sigemptyset(&action.sa_mask)
    action.sa_flags = 0
    _ = sigaction(SIGTERM, &action, nil)
    _ = sigaction(SIGINT, &action, nil)

    var ignore = sigaction()
    ignore.__sigaction_u.__sa_handler = SIG_IGN
    sigemptyset(&ignore.sa_mask)
    ignore.sa_flags = 0
    _ = sigaction(SIGPIPE, &ignore, nil)
}
