import XCTest
@testable import SteadCore

final class GroupLoneCollapseTests: XCTestCase {
    private func container(id: String, group: String?, dockerID: String? = nil, state: LocalContainerState = .pending) -> LocalContainer {
        LocalContainer(
            id: id,
            name: id,
            imageReference: "nginx:latest",
            dockerID: dockerID,
            state: state,
            groupID: group
        )
    }

    func testRemovesEmptyAndLoneGroupsAndKeepsPair() {
        let groups = [LocalGroup(name: "empty"), LocalGroup(name: "lone"), LocalGroup(name: "pair")]
        let containers = [
            container(id: "a", group: "lone", dockerID: "d-a", state: .running),
            container(id: "b", group: "pair", dockerID: "d-b"),
            container(id: "c", group: "pair", dockerID: "d-c"),
            container(id: "d", group: nil)
        ]
        let plan = GroupLoneCollapse.plan(groups: groups, containers: containers)
        XCTAssertEqual(plan.removedGroups, ["empty", "lone"])
        XCTAssertEqual(plan.remainingGroups.map(\.name), ["pair"])
        XCTAssertEqual(plan.lastMembers.count, 1)
        XCTAssertEqual(plan.lastMembers.first?.containerID, "a")
        XCTAssertEqual(plan.lastMembers.first?.dockerID, "d-a")
        XCTAssertEqual(plan.lastMembers.first?.wasRunning, true)
    }

    func testPairCreatedByTwoSequentialAddsStays() {
        // После drop-цикла: сначала создана группа, затем добавлены два участника.
        let groups = [LocalGroup(name: "Новая")]
        let containers = [
            container(id: "a", group: "Новая"),
            container(id: "b", group: "Новая")
        ]
        let plan = GroupLoneCollapse.plan(groups: groups, containers: containers)
        XCTAssertTrue(plan.removedGroups.isEmpty)
        XCTAssertEqual(plan.remainingGroups.map(\.name), ["Новая"])
        XCTAssertTrue(plan.lastMembers.isEmpty)
    }

    func testGroupWithOneMemberAfterRemovalCollapsesToApp() {
        let groups = [LocalGroup(name: "Группа")]
        let containers = [container(id: "a", group: "Группа", dockerID: "d-a")]
        let plan = GroupLoneCollapse.plan(groups: groups, containers: containers)
        XCTAssertEqual(plan.removedGroups, ["Группа"])
        XCTAssertTrue(plan.remainingGroups.isEmpty)
        XCTAssertEqual(plan.lastMembers.map(\.containerID), ["a"])
    }
}
