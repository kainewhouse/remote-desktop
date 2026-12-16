import XCTest
@testable import RDKit

final class InputBatchTests: XCTestCase {
    func testSoftKeysAreImmediateAndDoNotWaitForAnotherEvent() {
        var writes = [Data]()
        let input = VNCInputTranslator(width: 100, height: 80) { writes.append($0) }
        input.handle(.text("a"))
        XCTAssertEqual(writes, [Data([4,1,0,0,0,0,0,97, 4,0,0,0,0,0,0,97])])
        input.handle(.text("€"))
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes.last, Data([4,1,0,0,1,0,32,172, 4,0,0,0,1,0,32,172]))
        input.handle(.keyTap(code: MacKey.c, modifiers: .command))
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(writes.last, Data([4,1,0,0,0,0,255,235, 4,1,0,0,0,0,0,99,
                                          4,0,0,0,0,0,0,99, 4,0,0,0,0,0,255,235]))
    }

    func testPhysicalKeyEdgesAndWheelButtonsRemainInOrder() {
        var writes = [Data]()
        let input = VNCInputTranslator(width: 100, height: 80) { writes.append($0) }
        input.handle(.key(code: MacKey.a, down: true, modifiers: []))
        XCTAssertEqual(writes, [Data([4,1,0,0,0,0,0,97])])
        input.handle(.key(code: MacKey.a, down: false, modifiers: []))
        XCTAssertEqual(writes.last, Data([4,0,0,0,0,0,0,97]))
        input.handle(.scroll(dx: 0, dy: 48, phase: .changed))
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(writes.last, Data([5,8,0,50,0,40, 5,0,0,50,0,40,
                                          5,8,0,50,0,40, 5,0,0,50,0,40]))
        input.handle(.scroll(dx: 0, dy: 0, phase: .ended))
        XCTAssertEqual(writes.count, 3)
    }

    func testLongInputFlushesInBoundedChunks() {
        var writes = [Data]()
        let input = VNCInputTranslator(width: 100, height: 80) { writes.append($0) }
        input.handle(.text(String(repeating: "a", count: 513)))
        XCTAssertEqual(writes.map(\.count), [4096, 4096, 16])
    }
}
