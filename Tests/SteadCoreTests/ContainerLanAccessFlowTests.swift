// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ContainerLanAccessFlowTests: XCTestCase {
    private func makeContainer(id: String, name: String, lanAccess: Bool = false) -> LocalContainer {
        LocalContainer(
            id: id,
            name: name,
            imageReference: "nginx:latest",
            ports: [PortMapping(hostPort: 8080, containerPort: 80, protocol: "tcp")],
            lanAccess: lanAccess
        )
    }

    func testEnablingLanAccessUpdatesLocalRecordWithoutRecreating() {
        let original = makeContainer(id: "local-1", name: "web")
        let dockerID = "abcdef123456"
        var stored = original
        stored.dockerID = dockerID
        let before = [stored]
        let result = ContainerLanAccessFlow.applying(enabled: true, localID: "local-1", to: before)
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.containers.count, 1)
        let updated = result.containers[0]
        XCTAssertTrue(updated.lanAccess)
        // Пересоздание не выполняется: идентификаторы и параметры записи те же.
        XCTAssertEqual(updated.id, stored.id)
        XCTAssertEqual(updated.dockerID, dockerID)
        XCTAssertEqual(updated.name, stored.name)
        XCTAssertEqual(updated.imageReference, stored.imageReference)
        XCTAssertEqual(updated.ports, stored.ports)
        // Исходный список не мутирован.
        XCTAssertFalse(before[0].lanAccess)
        // Группы нет — итоговый доступ равен индивидуальному.
        XCTAssertTrue(ContainerNetworkAccess.effective(individual: updated.lanAccess, group: nil))
        XCTAssertEqual(
            ContainerLanAccessFlow.bindAddress(individual: updated.lanAccess, group: nil),
            "0.0.0.0"
        )
    }

    func testDisablingLanAccessRestoresLoopbackBind() {
        let stored = makeContainer(id: "local-2", name: "web", lanAccess: true)
        let result = ContainerLanAccessFlow.applying(enabled: false, localID: "local-2", to: [stored])
        XCTAssertTrue(result.changed)
        XCTAssertFalse(result.containers[0].lanAccess)
        XCTAssertEqual(
            ContainerLanAccessFlow.bindAddress(individual: result.containers[0].lanAccess, group: nil),
            "127.0.0.1"
        )
    }

    func testMissingRecordIsReportedNotChanged() {
        let unknown = ContainerLanAccessFlow.applying(enabled: true, localID: "нет-такой", to: [])
        XCTAssertFalse(unknown.changed)
        let emptyID = ContainerLanAccessFlow.applying(enabled: true, localID: "", to: [makeContainer(id: "a", name: "a")])
        XCTAssertFalse(emptyID.changed)
        XCTAssertFalse(emptyID.containers[0].lanAccess)
    }

    func testGroupAccessOverridesIndividualBindAddress() {
        let group = LocalGroup(name: "дом", lanAccess: true)
        let individual = makeContainer(id: "local-3", name: "web", lanAccess: false)
        XCTAssertEqual(
            ContainerLanAccessFlow.bindAddress(individual: individual.lanAccess, group: group),
            "0.0.0.0"
        )
        XCTAssertEqual(
            ContainerLanAccessFlow.bindAddress(individual: true, group: LocalGroup(name: "дом", lanAccess: false)),
            "0.0.0.0"
        )
    }
}
