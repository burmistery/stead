import XCTest
@testable import SteadCore

final class RequestCancellationTests: XCTestCase {
    func testRecognizesTaskCancellationAndURLError999() {
        XCTAssertTrue(RequestCancellation.isCancellation(CancellationError()))
        let urlCancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        XCTAssertTrue(RequestCancellation.isCancellation(urlCancelled))
    }

    func testDoesNotTreatRealTransportErrorsAsCancellation() {
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertFalse(RequestCancellation.isCancellation(timeout))
        let refused = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        XCTAssertFalse(RequestCancellation.isCancellation(refused))
    }
}
