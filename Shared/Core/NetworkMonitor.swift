import Foundation
import Network

/// Watches the device's network path so Soundstage can fail fast when off Wi-Fi and reconnect as
/// soon as home Wi-Fi returns or the local IP changes.
final class NetworkMonitor: @unchecked Sendable {
    static let shared = NetworkMonitor()

    struct Status: Equatable, Sendable {
        var isOnWiFi: Bool
        var localIP: String?
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "soundstage.network")
    private let lock = NSLock()
    private var _status = Status(isOnWiFi: true, localIP: nil)
    private var hasPath = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    private var onChange: (@Sendable (Status) -> Void)?

    var isOnWiFi: Bool {
        lock.withLock { _status.isOnWiFi }
    }

    var status: Status {
        lock.withLock { _status }
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handle(path)
        }
        monitor.start(queue: queue)
    }

    /// Registers a handler called whenever the Wi-Fi state or local IP updates.
    /// If a path has already been observed, delivers the current status immediately.
    func observe(_ handler: @escaping @Sendable (Status) -> Void) {
        let current: Status? = lock.withLock {
            onChange = handler
            return hasPath ? _status : nil
        }
        if let current { handler(current) }
    }

    /// Returns whether the device is on Wi-Fi, waiting only a few milliseconds if the very first
    /// path update hasn't arrived yet (e.g. a cold-start App Intent).
    func checkWiFi() async -> Bool {
        let immediate: Bool? = lock.withLock { hasPath ? _status.isOnWiFi : nil }
        if let immediate { return immediate }
        return await withCheckedContinuation { continuation in
            let alreadyReady: Bool? = lock.withLock {
                if hasPath { return _status.isOnWiFi }
                waiters.append(continuation)
                return nil
            }
            if let alreadyReady {
                continuation.resume(returning: alreadyReady)
                return
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                guard let self else { return }
                let (timedOut, fallback): ([CheckedContinuation<Bool, Never>], Bool) = self.lock.withLock {
                    let pending = self.waiters
                    self.waiters.removeAll()
                    return (pending, self._status.isOnWiFi)
                }
                for waiter in timedOut { waiter.resume(returning: fallback) }
            }
        }
    }

    private func handle(_ path: NWPath) {
        let wifi = Self.isLocalNetwork(path)
        let ip = wifi ? LocalNetwork.ownAddress() : nil
        let next = Status(isOnWiFi: wifi, localIP: ip)

        let (pendingWaiters, handler, shouldNotify): ([CheckedContinuation<Bool, Never>], (@Sendable (Status) -> Void)?, Bool) = lock.withLock {
            let first = !hasPath
            let changed = first || _status != next
            hasPath = true
            _status = next
            let pending = waiters
            waiters.removeAll()
            return (pending, onChange, changed)
        }

        for waiter in pendingWaiters {
            waiter.resume(returning: wifi)
        }
        if shouldNotify, let handler {
            handler(next)
        }
    }

    /// Only says "not on Wi-Fi" when that's certain (no connection at all, or mobile data only),
    /// so an unusual setup (a VPN, a travel router) never locks the controls out.
    private static func isLocalNetwork(_ path: NWPath) -> Bool {
        guard path.status == .satisfied else { return false }
        if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) { return true }
        return !path.usesInterfaceType(.cellular)
    }
}
