import Foundation
import Combine
import RDKit

/// Pairing window: a 6-digit code valid for 2 minutes, closed after 5 failed attempts
/// or a successful pairing.
///
/// The lock-protected core is queried from connection queues during handshakes;
/// the `@Published` mirror is updated on the main thread for the UI.
final class PairingManager: ObservableObject, @unchecked Sendable {
    static let windowDuration: TimeInterval = 120
    static let maxAttempts = 5

    // UI state (main thread only).
    @Published private(set) var isOpen = false
    @Published private(set) var code = ""
    @Published private(set) var expiresAt = Date.distantPast
    @Published private(set) var attemptsLeft = PairingManager.maxAttempts
    @Published private(set) var lastMessage: String?

    private struct Core {
        var code: String?
        var expiresAt = Date.distantPast
        var failures = 0
        var token = 0
    }
    private let lock = NSLock()
    private var core = Core()

    /// Opens (or re-opens) the window with a fresh code, or with `fixedCode` (debug hook).
    func open(fixedCode: String? = nil) {
        let newCode = fixedCode ?? PairingSecret.randomCode()
        let expires = Date().addingTimeInterval(Self.windowDuration)
        let token: Int = lock.withLock {
            core.code = newCode
            core.expiresAt = expires
            core.failures = 0
            core.token += 1
            return core.token
        }
        Log.pairing.notice("Pairing window opened (2 min)")
        publish(message: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.windowDuration + 0.1) { [weak self] in
            guard let self else { return }
            let expired: Bool = self.lock.withLock {
                guard self.core.token == token, self.core.code != nil else { return false }
                self.core.code = nil
                return true
            }
            if expired {
                Log.pairing.notice("Pairing window expired")
                self.publish(message: "Pairing code expired.")
            }
        }
    }

    func close(message: String? = nil) {
        lock.withLock { core.code = nil }
        publish(message: message)
    }

    /// Auth secret for a pair-mode hello, or nil if the window is closed/expired.
    func currentSecret() -> Data? {
        lock.withLock {
            guard let code = core.code, Date() < core.expiresAt else { return nil }
            return PairingSecret.fromCode(code)
        }
    }

    func recordFailure() {
        let closed: Bool = lock.withLock {
            guard core.code != nil else { return false }
            core.failures += 1
            if core.failures >= Self.maxAttempts {
                core.code = nil
                return true
            }
            return false
        }
        if closed {
            Log.pairing.warning("Pairing window closed after \(Self.maxAttempts) failed attempts")
            publish(message: "Too many wrong codes. Pairing closed.")
        } else {
            Log.pairing.warning("Pairing attempt failed (wrong code)")
            publish(message: "Wrong code entered.")
        }
    }

    func recordSuccess(deviceName: String) {
        lock.withLock { core.code = nil }
        Log.pairing.notice("Paired with \(deviceName, privacy: .public)")
        publish(message: "Paired with \(deviceName).")
    }

    private func publish(message: String?) {
        let snapshot = lock.withLock { core }
        DispatchQueue.main.async { [self] in
            isOpen = snapshot.code != nil
            code = snapshot.code ?? ""
            expiresAt = snapshot.expiresAt
            attemptsLeft = max(0, Self.maxAttempts - snapshot.failures)
            lastMessage = message
        }
    }
}
