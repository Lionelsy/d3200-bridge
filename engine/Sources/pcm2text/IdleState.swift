import Foundation

final class IdleState: @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        var armed: Bool
        var deadlineNs: UInt64
    }

    private let lock = NSLock()
    private var enabled = false
    private var deadlineNs: UInt64 = 0
    private var activeRequests = 0
    private let onExpire: @Sendable () -> Void

    init(onExpire: @escaping @Sendable () -> Void = { requestShutdown() }) {
        self.onExpire = onExpire
    }

    static func nowNs() -> UInt64 {
        return DispatchTime.now().uptimeNanoseconds
    }

    private static func timeoutNs(_ seconds: Int) -> UInt64 {
        return UInt64(max(0, seconds)) * 1_000_000_000
    }

    func arm(readyTimeNs: UInt64, timeoutSeconds: Int) {
        lock.lock()
        defer { lock.unlock() }
        enabled = timeoutSeconds > 0
        if timeoutSeconds > 0 {
            deadlineNs = readyTimeNs + IdleState.timeoutNs(timeoutSeconds)
        }
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(armed: enabled, deadlineNs: deadlineNs)
    }

    func activeCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return activeRequests
    }

    func requestStarted(timeoutSeconds: Int) {
        lock.lock()
        defer { lock.unlock() }
        activeRequests += 1
        if enabled && timeoutSeconds > 0 {
            deadlineNs = IdleState.nowNs() + IdleState.timeoutNs(timeoutSeconds)
        }
    }

    func requestFinished(timeoutSeconds: Int, completed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if activeRequests > 0 {
            activeRequests -= 1
        }
        if completed && enabled && timeoutSeconds > 0 {
            deadlineNs = IdleState.nowNs() + IdleState.timeoutNs(timeoutSeconds)
        }
    }

    @discardableResult
    func expireIfIdle(timeoutSeconds: Int) -> Bool {
        if timeoutSeconds <= 0 {
            return false
        }
        lock.lock()
        if !enabled || activeRequests != 0 {
            lock.unlock()
            return false
        }
        if IdleState.nowNs() < deadlineNs {
            lock.unlock()
            return false
        }
        lock.unlock()
        onExpire()
        return true
    }

    func pollTimeoutMs(timeoutSeconds: Int, fallbackMs: Int) -> Int32 {
        if timeoutSeconds <= 0 {
            return Int32(max(0, fallbackMs))
        }
        lock.lock()
        defer { lock.unlock() }
        if !enabled || activeRequests != 0 {
            return Int32(max(0, fallbackMs))
        }
        let now = IdleState.nowNs()
        if now >= deadlineNs {
            return 0
        }
        let remainingMs = (deadlineNs - now) / 1_000_000
        if remainingMs == 0 {
            return 0
        }
        if remainingMs < UInt64(max(0, fallbackMs)) {
            return Int32(remainingMs)
        }
        return Int32(max(0, fallbackMs))
    }
}

final class ActiveRequestGuard {
    private let idle: IdleState
    private let timeoutSeconds: Int
    private let isCompleted: () -> Bool
    private var finished = false

    init(
        idle: IdleState,
        timeoutSeconds: Int,
        refreshIdleDeadline: () -> Void,
        isCompleted: @escaping () -> Bool
    ) {
        self.idle = idle
        self.timeoutSeconds = timeoutSeconds
        self.isCompleted = isCompleted
        idle.requestStarted(timeoutSeconds: timeoutSeconds)
        refreshIdleDeadline()
    }

    func finish() {
        guard !finished else { return }
        finished = true
        idle.requestFinished(timeoutSeconds: timeoutSeconds, completed: isCompleted())
    }

    deinit {
        finish()
    }
}
