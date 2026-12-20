import XCTest
@testable import SteadCore

final class ContainerAutoStartTests: XCTestCase {
    private func makeContainer(_ id: String, autoStart: Bool) -> LocalContainer {
        LocalContainer(id: id, name: "app-\(id)", imageReference: "nginx:alpine", autoStart: autoStart)
    }

    func testSelectsOnlyEnabledContainers() {
        var tracker = ContainerAutoStartTracker()
        let containers = [
            makeContainer("a", autoStart: true),
            makeContainer("b", autoStart: false),
            makeContainer("c", autoStart: true),
        ]
        let selected = tracker.candidates(from: containers)
        XCTAssertEqual(selected.map(\.id), ["a", "c"])
        XCTAssertTrue(tracker.didScheduleAtLaunch)
        XCTAssertEqual(tracker.scheduledIDs, ["a", "c"])
    }

    func testCandidatesAreNotRepeatedInSameSession() {
        var tracker = ContainerAutoStartTracker()
        let containers = [makeContainer("a", autoStart: true)]
        XCTAssertEqual(tracker.candidates(from: containers).map(\.id), ["a"])
        XCTAssertTrue(tracker.candidates(from: containers).isEmpty)
        XCTAssertTrue(tracker.candidates(from: [makeContainer("new", autoStart: true)]).isEmpty)
        var nextProcess = ContainerAutoStartTracker()
        XCTAssertEqual(nextProcess.candidates(from: containers).map(\.id), ["a"])
    }

    func testManuallyStoppedContainerIsNotAutoStartedInSameSession() {
        var tracker = ContainerAutoStartTracker()
        tracker.markManuallyStopped(localID: "a")
        tracker.markManuallyStopped(localID: nil)
        XCTAssertTrue(tracker.isManuallyStopped(localID: "a"))
        let containers = [makeContainer("a", autoStart: true), makeContainer("b", autoStart: true)]
        XCTAssertEqual(tracker.candidates(from: containers).map(\.id), ["b"])
        var nextProcess = ContainerAutoStartTracker()
        XCTAssertEqual(nextProcess.candidates(from: containers).map(\.id), ["a", "b"])
    }
}
