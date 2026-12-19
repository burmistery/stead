import XCTest
import DockerAPIKit
@testable import SteadCore

final class ContainerRowsAndDeletionTests: XCTestCase {
    private func local(
        id: String,
        name: String,
        dockerID: String? = nil,
        groupID: String? = nil
    ) -> LocalContainer {
        LocalContainer(
            id: id,
            name: name,
            imageReference: "neosmemo/memos:latest",
            dockerID: dockerID,
            state: .running,
            groupID: groupID
        )
    }

    private func docker(id: String, name: String) -> DockerContainer {
        DockerContainer(
            id: id,
            names: ["/\(name)"],
            image: "neosmemo/memos:latest",
            state: "running"
        )
    }

    private func row(
        id: String,
        name: String,
        localID: String?,
        dockerID: String?
    ) -> ContainerRow {
        ContainerRow(
            id: id,
            displayName: name,
            image: "neosmemo/memos:latest",
            stateLabel: "работает",
            details: "",
            localID: localID,
            dockerID: dockerID,
            isPending: false,
            error: nil
        )
    }

    // MARK: - Сведение дубля local без dockerID + один Docker с тем же именем

    func testAdoptsSingleDockerContainerWithSameUniqueName() {
        let local = [local(id: "local-it", name: "it-tools")]
        let docker = [
            docker(id: "cid-it", name: "it-tools"),
            docker(id: "cid-other", name: "other")
        ]

        let adopted = CatalogMerge.adoptingUniqueNameDockerIDs(local: local, docker: docker)

        XCTAssertEqual(adopted.count, 1)
        XCTAssertEqual(adopted[0].id, "local-it")
        XCTAssertEqual(adopted[0].dockerID, "cid-it")

        let rows = CatalogMerge.containers(local: adopted, docker: docker, dockerKnown: true)
        let itRows = rows.filter { $0.displayName == "it-tools" }
        XCTAssertEqual(itRows.count, 1, "дубль it-tools должен свестись в одну строку")
        XCTAssertEqual(itRows[0].localID, "local-it")
        XCTAssertEqual(itRows[0].dockerID, "cid-it")
        XCTAssertEqual(rows.filter { $0.displayName == "other" }.count, 1)
    }

    func testDoesNotMergeWhenLocalAlreadyHasActualDockerID() {
        let local = [
            local(id: "local-a", name: "it-tools", dockerID: "cid-a"),
            local(id: "local-b", name: "other")
        ]
        let docker = [
            docker(id: "cid-a", name: "it-tools"),
            docker(id: "cid-b", name: "other")
        ]

        let adopted = CatalogMerge.adoptingUniqueNameDockerIDs(local: local, docker: docker)

        XCTAssertEqual(adopted[0].dockerID, "cid-a")
        XCTAssertEqual(adopted[1].dockerID, "cid-b")
    }

    func testDoesNotMergeWhenTwoDockerContainersShareName() {
        let local = [local(id: "local-it", name: "it-tools")]
        let docker = [
            docker(id: "cid-1", name: "it-tools"),
            docker(id: "cid-2", name: "it-tools")
        ]

        let adopted = CatalogMerge.adoptingUniqueNameDockerIDs(local: local, docker: docker)
        XCTAssertNil(adopted[0].dockerID, "при двух Docker-контейнерах с одинаковым именем сводить нельзя")

        let rows = CatalogMerge.containers(local: adopted, docker: docker, dockerKnown: true)
        let paired = rows.filter { $0.localID == "local-it" && $0.dockerID != nil }
        XCTAssertTrue(paired.isEmpty)
    }

    func testDoesNotMergeWhenTwoLocalRecordsShareName() {
        let local = [
            local(id: "local-1", name: "it-tools"),
            local(id: "local-2", name: "it-tools")
        ]
        let docker = [docker(id: "cid-1", name: "it-tools")]

        let adopted = CatalogMerge.adoptingUniqueNameDockerIDs(local: local, docker: docker)
        XCTAssertNil(adopted[0].dockerID, "при двух локальных записях с одним именем сводить нельзя")
        XCTAssertNil(adopted[1].dockerID)
    }

    // MARK: - Удаление Docker-only строки (без localID)

    func testDeletionPlanForDockerOnlyRowHasDockerIDAndKeepsLocalList() {
        let unrelated = local(id: "local-keep", name: "keep")
        let plan = ContainerDeletionFlow.plan(
            rows: [row(id: "docker-cid-9", name: "it-tools", localID: nil, dockerID: "cid-9")],
            local: [unrelated]
        )

        XCTAssertTrue(plan.localIDs.isEmpty)
        XCTAssertEqual(plan.dockerIDs, ["cid-9"])
        XCTAssertTrue(plan.affectedGroups.isEmpty)
        XCTAssertEqual(plan.remainingLocal, [unrelated])
    }

    func testDeletionPlanForLocalRowRemovesLocalAndTracksGroup() {
        let keep = local(id: "local-keep", name: "keep")
        let remove = local(id: "local-rm", name: "it-tools", dockerID: "cid-1", groupID: "group-1")
        let plan = ContainerDeletionFlow.plan(
            rows: [
                row(id: "local-rm", name: "it-tools", localID: "local-rm", dockerID: "cid-1"),
                row(id: "dup", name: "it-tools", localID: "local-rm", dockerID: "cid-1")
            ],
            local: [keep, remove]
        )

        XCTAssertEqual(plan.localIDs, ["local-rm"])
        XCTAssertEqual(plan.dockerIDs, ["cid-1"], "dockerID не должен дублироваться")
        XCTAssertEqual(plan.affectedGroups, ["group-1"])
        XCTAssertEqual(plan.remainingLocal, [keep])
    }

    func testQueueingPendingDeletesForDockerOnlyRowDoesNotTouchVolumesByDefault() {
        let initial = PendingDeletes(
            containerIDs: ["old"],
            imageReferences: ["img"],
            removeVolumes: ["old"]
        )

        let queued = ContainerDeletionFlow.queueingPendingDeletes(
            initial,
            dockerIDs: ["cid-9"],
            removeVolumes: false
        )

        XCTAssertEqual(queued.containerIDs, ["old", "cid-9"])
        XCTAssertEqual(queued.removeVolumes, ["old"], "без removeVolumes тома не удаляются")
        XCTAssertEqual(queued.imageReferences, ["img"])

        let repeated = ContainerDeletionFlow.queueingPendingDeletes(
            queued,
            dockerIDs: ["cid-9"],
            removeVolumes: false
        )
        XCTAssertEqual(repeated.containerIDs, ["old", "cid-9"])
    }

    func testQueueingPendingDeletesWithRemoveVolumesAndResultHandling() {
        let queued = ContainerDeletionFlow.queueingPendingDeletes(
            PendingDeletes(),
            dockerIDs: ["cid-9"],
            removeVolumes: true
        )
        XCTAssertEqual(queued.containerIDs, ["cid-9"])
        XCTAssertEqual(queued.removeVolumes, ["cid-9"])

        let failed = ContainerDeletionFlow.applyingDeleteResult(queued, dockerID: "cid-9", succeeded: false)
        XCTAssertEqual(failed, queued, "ошибка удаления оставляет dockerID в очереди")

        let succeeded = ContainerDeletionFlow.applyingDeleteResult(queued, dockerID: "cid-9", succeeded: true)
        XCTAssertTrue(succeeded.containerIDs.isEmpty)
        XCTAssertTrue(succeeded.removeVolumes.isEmpty)
    }
}
