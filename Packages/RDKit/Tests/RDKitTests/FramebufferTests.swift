import XCTest
@testable import RDKit

final class FramebufferTests: XCTestCase {
    func testDirtyTilesCoalesceAndTrackEdges() throws {
        let fb = Framebuffer()
        fb.resize(width: 300, height: 260)
        let initial = try XCTUnwrap(fb.takeDirtyTiles())
        XCTAssertEqual(initial.tiles.count, 4)
        XCTAssertNil(fb.takeDirtyTiles())
        fb.withLock { fb.fillLocked(x: 255, y: 255, w: 2, h: 2, color: 0xff00) }
        let changed = try XCTUnwrap(fb.takeDirtyTiles())
        XCTAssertEqual(changed.tiles.count, 4)
        XCTAssertEqual(changed.tiles.first { $0.column == 1 && $0.row == 1 }?.rect.size,
                       CGSize(width: 44, height: 4))
        XCTAssertNil(fb.takeDirtyTiles())
    }

    func testResizeInvalidatesSnapshotAndMarksAllDirty() throws {
        let fb = Framebuffer()
        fb.resize(width: 300, height: 260)
        let old = try XCTUnwrap(fb.takeDirtyTiles())
        fb.resize(width: 10, height: 20)
        XCTAssertFalse(fb.isCurrentGeneration(old.generation))
        let current = try XCTUnwrap(fb.takeDirtyTiles())
        XCTAssertTrue(fb.isCurrentGeneration(current.generation))
        XCTAssertEqual(current.tiles.count, 1)
        XCTAssertEqual(current.tiles[0].rect.size, CGSize(width: 10, height: 20))
        fb.markAllDirty()
        XCTAssertEqual(fb.takeDirtyTiles()?.tiles.count, 1)
    }
}
