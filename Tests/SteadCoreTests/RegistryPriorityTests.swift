import XCTest
import OCIKit
@testable import SteadCore

final class RegistryPriorityTests: XCTestCase {
    func testOrderedHostsKeepsDockerHubFirstByDefault() {
        let order = RegistryPriority.orderedHosts(
            available: ["ghcr.io", "registry-1.docker.io", "quay.io"],
            saved: []
        )
        XCTAssertEqual(order, ["registry-1.docker.io", "ghcr.io", "quay.io"])
    }

    func testOrderedHostsAlwaysIncludesDockerHubAndRespectsSavedOrder() {
        let order = RegistryPriority.orderedHosts(
            available: ["quay.io"],
            saved: ["ghcr.io", "ghcr.io", "registry-1.docker.io", "removed.example"]
        )
        XCTAssertEqual(order, ["registry-1.docker.io", "quay.io"])
    }

    func testOrderedHostsCanPutGhcrBeforeDockerHub() {
        let order = RegistryPriority.orderedHosts(
            available: ["registry-1.docker.io", "ghcr.io"],
            saved: ["ghcr.io", "registry-1.docker.io"]
        )
        XCTAssertEqual(order, ["ghcr.io", "registry-1.docker.io"])
    }

    func testCandidatesUseRegistryOrderForShortName() {
        let candidates = RegistryPriority.candidates(
            for: "home-assistant/home-assistant:stable",
            orderedHosts: ["ghcr.io", "registry-1.docker.io"]
        )
        XCTAssertEqual(candidates, [
            RegistryCandidate(
                host: "ghcr.io",
                reference: "ghcr.io/home-assistant/home-assistant:stable",
                isDockerHub: false
            ),
            RegistryCandidate(
                host: "registry-1.docker.io",
                reference: "docker.io/home-assistant/home-assistant:stable",
                isDockerHub: true
            ),
        ])
    }

    func testCandidatesOfficialImageHaveNoLibraryPrefixOutsideHub() {
        let candidates = RegistryPriority.candidates(
            for: "nginx:alpine",
            orderedHosts: ["ghcr.io", "registry-1.docker.io"]
        )
        XCTAssertEqual(candidates.map(\.reference), [
            "ghcr.io/nginx:alpine",
            "docker.io/library/nginx:alpine",
        ])
    }

    func testCandidatesExplicitRegistryDoesNotSearchOthers() {
        let candidates = RegistryPriority.candidates(
            for: "ghcr.io/team/app:1.0",
            orderedHosts: ["registry-1.docker.io", "ghcr.io"]
        )
        XCTAssertEqual(candidates, [
            RegistryCandidate(
                host: "ghcr.io",
                reference: "ghcr.io/team/app:1.0",
                isDockerHub: false
            ),
        ])
        let hub = RegistryPriority.candidates(
            for: "docker.io/library/nginx:latest",
            orderedHosts: ["ghcr.io", "registry-1.docker.io"]
        )
        XCTAssertEqual(hub.map(\.reference), ["docker.io/library/nginx:latest"])
    }

    func testMovedMatchesSwiftUIMoveSemantics() {
        let items = ["hub", "ghcr.io", "quay.io"]
        XCTAssertEqual(
            RegistryPriority.moved(items, fromOffsets: IndexSet(integer: 0), toOffset: 3),
            ["ghcr.io", "quay.io", "hub"]
        )
        XCTAssertEqual(
            RegistryPriority.moved(items, fromOffsets: IndexSet(integer: 1), toOffset: 0),
            ["ghcr.io", "hub", "quay.io"]
        )
        // Вставка «на себя же» ничего не меняет (SwiftUI передаёт toOffset=i+1).
        XCTAssertEqual(
            RegistryPriority.moved(items, fromOffsets: IndexSet(integer: 1), toOffset: 2),
            items
        )
    }
}
