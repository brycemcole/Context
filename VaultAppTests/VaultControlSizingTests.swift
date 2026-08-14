import XCTest
@testable import VaultApp

final class VaultControlSizingTests: XCTestCase {
    func testActionTargetsUseTheSharedFortyEightPointHeight() {
        XCTAssertEqual(VaultControlSizing.actionHeight, 48)
        XCTAssertEqual(VaultControlSizing.iconActionSize, 48)
    }

    func testVisibleActionLabelRemainsSmallerThanItsHitTarget() {
        XCTAssertLessThan(
            VaultControlSizing.compactActionLabelHeight,
            VaultControlSizing.actionHeight
        )
    }
}
