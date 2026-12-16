import XCTest
@testable import RDKit

final class RefreshPacingTests: XCTestCase {
    let ms: UInt64 = 1_000_000

    private func animatedScreen() -> RefreshPacing {
        var pacing = RefreshPacing()
        pacing.completed(bytes: 4_000_000, duration: 600 * ms, now: 600 * ms)
        XCTAssertEqual(pacing.remaining(now: 600 * ms), 0)
        pacing.completed(bytes: 4_000_000, duration: 600 * ms, now: 1200 * ms)
        return pacing
    }

    func testRepeatedHeavyUpdatesLeaveRoomForInput() {
        var pacing = animatedScreen()
        XCTAssertEqual(pacing.remaining(now: 1200 * ms), 600 * ms)
        pacing.input(.key, now: 1750 * ms)
        XCTAssertEqual(pacing.remaining(now: 1800 * ms), 300 * ms)
        pacing.input(.key, now: 2390 * ms)
        XCTAssertEqual(pacing.remaining(now: 2400 * ms), 0)
    }

    func testClicksAndScrollingGetPromptFeedback() {
        var pacing = animatedScreen()
        pacing.input(.click, now: 1210 * ms)
        XCTAssertEqual(pacing.remaining(now: 1210 * ms), 50 * ms)
        pacing.input(.motion, now: 1220 * ms)
        XCTAssertEqual(pacing.remaining(now: 1220 * ms), 0)
        pacing.completed(bytes: 2_000_000, duration: 300 * ms, now: 1520 * ms)
        XCTAssertEqual(pacing.remaining(now: 1520 * ms), 0)
    }

    func testNoPauseForStillDesktopOrFastTransfers() {
        var pacing = animatedScreen()
        for (bytes, duration) in [(1_024, 300), (6_000_000, 40)] {
            for _ in 0..<3 {
                pacing.completed(bytes: bytes, duration: UInt64(duration) * ms, now: 1800 * ms)
                XCTAssertEqual(pacing.remaining(now: 1800 * ms), 0)
            }
        }
    }
}
