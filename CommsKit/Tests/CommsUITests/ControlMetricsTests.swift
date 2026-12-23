import XCTest
@testable import CommsUI

final class ControlMetricsTests: XCTestCase {
    func testBubbleTextFollowsTheChosenTextSizeAndOnlyTheText() {
        let base = BubbleMetrics.iOS
        XCTAssertEqual(base.textScaled(by: 1), base, "the standard size is unchanged")
        let big = base.textScaled(by: 1.5)
        XCTAssertEqual(big.bodySize, base.bodySize * 1.5)
        XCTAssertEqual(big.captionSize, base.captionSize * 1.5)
        XCTAssertGreaterThanOrEqual(big.minHeight, big.lineHeight + 2 * big.padV, "one line still fits its bubble")
        XCTAssertEqual(big.radius, base.radius)
        XCTAssertEqual(big.mediaMaxWidth, base.mediaMaxWidth)
    }
}
