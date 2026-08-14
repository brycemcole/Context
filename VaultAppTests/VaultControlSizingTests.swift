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

@MainActor
final class VaultEntryTransferStateTests: XCTestCase {
    func testOperationCarriesCurrentItemAndProgressThroughCompletion() {
        let state = VaultEntryTransferState()
        let previewURL = URL(fileURLWithPath: "/tmp/current-photo.jpg")
        let operationID = state.log(
            "Importing Photos",
            detail: "Preparing",
            progress: 0,
            currentItemName: "Photo 1",
            systemImage: "photo",
            cancellation: {}
        )

        state.update(
            operationID,
            detail: "Encrypting item 2 of 4",
            progress: 0.5,
            currentItemName: "Photo 2",
            previewURL: previewURL
        )

        XCTAssertEqual(state.operations.count, 1)
        XCTAssertEqual(state.operations[0].detail, "Encrypting item 2 of 4")
        XCTAssertEqual(state.operations[0].progress, 0.5)
        XCTAssertEqual(state.operations[0].currentItemName, "Photo 2")
        XCTAssertEqual(state.operations[0].previewURL, previewURL)
        XCTAssertTrue(state.canCancel(operationID))

        state.complete(operationID, label: "Imported Photos")

        XCTAssertEqual(state.operations.count, 1)
        XCTAssertFalse(state.operations[0].isActive)
        XCTAssertEqual(state.operations[0].progress, 1)
        XCTAssertEqual(state.activeOperationCount, 0)
    }

    func testCancellationMarksTheSameOperationAndInvokesHandler() {
        let state = VaultEntryTransferState()
        var cancellationInvoked = false
        let operationID = state.log("Importing", cancellation: { cancellationInvoked = true })

        state.cancel(operationID)

        XCTAssertTrue(cancellationInvoked)
        XCTAssertTrue(state.isCancellationRequested(operationID))
        XCTAssertFalse(state.operations[0].isActive)
        XCTAssertTrue(state.operations[0].label.hasPrefix("Cancelled:"))
        XCTAssertEqual(state.activeOperationCount, 0)
    }

    func testClearCompletedKeepsRunningOperations() {
        let state = VaultEntryTransferState()
        let runningID = state.log("Running", cancellation: {})
        let completedID = state.log("Finished")
        state.complete(completedID)

        state.clearCompleted()

        XCTAssertEqual(state.operations.map(\.id), [runningID])
        XCTAssertEqual(state.activeOperationCount, 1)
        XCTAssertTrue(state.canCancel(runningID))
    }
}
