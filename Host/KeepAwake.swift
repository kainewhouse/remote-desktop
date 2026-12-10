import Foundation
import IOKit.pwr_mgt

/// Holds a no-idle-display-sleep assertion while at least one client is streaming,
/// and declares user activity on input so the display wakes up.
final class KeepAwake: @unchecked Sendable {
    static let shared = KeepAwake()

    private let lock = NSLock()
    private var holders = 0
    private var assertionID: IOPMAssertionID = 0
    private var activityID: IOPMAssertionID = 0
    private var lastActivity: TimeInterval = 0

    func acquire() {
        lock.withLock {
            holders += 1
            guard holders == 1 else { return }
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Remote Desktop client is streaming" as CFString,
                                                &assertionID)
            if r != kIOReturnSuccess {
                Log.server.error("IOPMAssertionCreateWithName failed: \(r)")
                assertionID = 0
            } else {
                Log.server.info("Keep-awake assertion taken")
            }
        }
    }

    func release() {
        lock.withLock {
            guard holders > 0 else { return }
            holders -= 1
            guard holders == 0, assertionID != 0 else { return }
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            Log.server.info("Keep-awake assertion released")
        }
    }

    /// Wakes the display / resets the idle timer. Rate-limited to once per second.
    func declareUserActivity() {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastActivity >= 1 else { return }
            lastActivity = now
            IOPMAssertionDeclareUserActivity("Remote Desktop input" as CFString, kIOPMUserActiveLocal, &activityID)
        }
    }
}
