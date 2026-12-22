import Foundation
import Network

extension NWListener {
    /// Specify the port only in the endpoint. Also passing it as `on:` makes
    /// Network.framework reject the listener at creation with EINVAL (22).
    static func loopback(using parameters: NWParameters = .tcp, port: NWEndpoint.Port = .any) throws -> NWListener {
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        return try NWListener(using: parameters)
    }

    /// Never give iOS a guessed port or port zero. The caller owns the listener
    /// and can cancel it while the bind is pending.
    @MainActor
    func startAndWaitForPort() async -> UInt16? {
        await withCheckedContinuation { continuation in
            let once = OnceFlag()
            stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let actual = self?.port?.rawValue ?? 0
                    if once.claim() { continuation.resume(returning: actual == 0 ? nil : actual) }
                case .failed, .cancelled, .waiting:
                    if once.claim() { continuation.resume(returning: nil) }
                default: break
                }
            }
            start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }
}

/// Makes sure a continuation is resumed exactly once, whichever callback fires first.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
