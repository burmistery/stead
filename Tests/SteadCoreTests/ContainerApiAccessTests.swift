import XCTest
@testable import SteadCore

final class ContainerApiAccessTests: XCTestCase {
    func testFullAccessDetectedByLabel() {
        // Метку читает и гостевой агент (guest/agent/scope.go: dockerAPIAccessLabel).
        XCTAssertEqual(ContainerApiAccess.label, "stead.dockerApi")
        XCTAssertTrue(ContainerApiAccess.isFull(labels: ["stead.dockerApi": "full"]))
        XCTAssertTrue(ContainerApiAccess.isFull(labels: ["stead.dockerApi": " FULL "]))
        XCTAssertFalse(ContainerApiAccess.isFull(labels: ["stead.dockerApi": "partial"]))
        XCTAssertFalse(ContainerApiAccess.isFull(labels: ["stead.name": "Portainer"]))
        XCTAssertFalse(ContainerApiAccess.isFull(labels: [:]))
    }

    func testLabelsToggleKeepsOtherLabels() {
        let base = ["stead.name": "Portainer", "x": "1"]
        let on = ContainerApiAccess.labels(base, full: true)
        XCTAssertEqual(on["stead.dockerApi"], "full")
        XCTAssertEqual(on["stead.name"], "Portainer")
        XCTAssertEqual(on["x"], "1")
        let off = ContainerApiAccess.labels(on, full: false)
        XCTAssertNil(off["stead.dockerApi"])
        XCTAssertEqual(off["stead.name"], "Portainer")
        XCTAssertEqual(off["x"], "1")
    }
}
