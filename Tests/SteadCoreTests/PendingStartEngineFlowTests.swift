import XCTest
@testable import SteadCore

final class PendingStartEngineFlowTests: XCTestCase {
    private typealias Pending = PendingStartEngineFlow.Pending

    func testEmptyQueueWaits() {
        XCTAssertEqual(PendingStartEngineFlow.decide([], downloadActive: false), .wait)
        XCTAssertEqual(PendingStartEngineFlow.decide([], downloadActive: true), .wait)
    }

    func testReadyImageStartsEngine() {
        let pending = [Pending(reference: "nextcloud:29", imageReady: true)]
        XCTAssertEqual(PendingStartEngineFlow.decide(pending, downloadActive: false), .startEngine)
    }

    func testMissingImageIsPreparedBeforeEngine() {
        let pending = [
            Pending(reference: "nextcloud:29", imageReady: true),
            Pending(reference: "nginx:latest", imageReady: false),
        ]
        XCTAssertEqual(
            PendingStartEngineFlow.decide(pending, downloadActive: false),
            .prepareImage("nginx:latest")
        )
    }

    func testActiveDownloadDefersPreparationAndEngine() {
        let pending = [Pending(reference: "nginx:latest", imageReady: false)]
        XCTAssertEqual(PendingStartEngineFlow.decide(pending, downloadActive: true), .wait)

        let ready = [Pending(reference: "nginx:latest", imageReady: true)]
        XCTAssertEqual(PendingStartEngineFlow.decide(ready, downloadActive: true), .wait)
    }

    func testBlockedImageDoesNotLoopAndDoesNotStartEngine() {
        let pending = [Pending(reference: "nginx:latest", imageReady: false, blocked: true)]
        XCTAssertEqual(PendingStartEngineFlow.decide(pending, downloadActive: false), .wait)
    }

    func testBlockedImageIsSkippedForOtherPending() {
        let pending = [
            Pending(reference: "nginx:latest", imageReady: false, blocked: true),
            Pending(reference: "redis:7", imageReady: false),
        ]
        XCTAssertEqual(
            PendingStartEngineFlow.decide(pending, downloadActive: false),
            .prepareImage("redis:7")
        )
    }

    func testContainerWithoutImageDoesNotBlockEngine() {
        let pending = [Pending(reference: "", imageReady: false)]
        XCTAssertEqual(PendingStartEngineFlow.decide(pending, downloadActive: false), .startEngine)
    }
}
