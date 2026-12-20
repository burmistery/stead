import XCTest
@testable import SteadCore

final class ContainerDataClearTests: XCTestCase {
    func testVolumesToRemoveUnionsLocalAndInspectedAndSkipsShared() {
        let local = [
            ContainerMount(volumeName: "data", containerPath: "/data"),
            ContainerMount(volumeName: "memos", containerPath: "/var/opt/memos"),
        ]
        let inspected = [
            ContainerMount(volumeName: "memos", containerPath: "/var/opt/memos"),
            ContainerMount(volumeName: "cache", containerPath: "/cache"),
            ContainerMount(volumeName: "", containerPath: "/empty"),
        ]
        let names = ContainerDataClear.volumesToRemove(
            local: local,
            inspected: inspected,
            usedByOthers: ["memos"]
        )
        XCTAssertEqual(names, ["cache", "data"])
    }

    func testUsedByOthersExcludesCurrentContainer() {
        let a = LocalContainer(name: "a", imageReference: "nginx:latest", mounts: [
            ContainerMount(volumeName: "shared", containerPath: "/data"),
            ContainerMount(volumeName: "own", containerPath: "/own"),
        ])
        let b = LocalContainer(name: "b", imageReference: "nginx:latest", mounts: [
            ContainerMount(volumeName: "shared", containerPath: "/data"),
        ])
        let refs = ContainerDataClear.usedByOthers([a, b], excludingID: a.id)
        XCTAssertEqual(refs, ["shared"])
        XCTAssertTrue(ContainerDataClear.usedByOthers([a], excludingID: a.id).isEmpty)
    }

    func testVolumesToRemoveEmptyWhenNothingMounted() {
        XCTAssertEqual(
            ContainerDataClear.volumesToRemove(local: [], inspected: [], usedByOthers: []),
            []
        )
    }
}
