// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

private actor NetworkRemovalRecorder {
    private(set) var started: [String] = []
    private(set) var finished: [String] = []

    func recordStart(_ name: String) { started.append(name) }
    func recordFinish(_ name: String) { finished.append(name) }
    func snapshot() -> (started: [String], finished: [String]) { (started, finished) }
}

private actor NetworkFailureRecorder {
    private var items: [(name: String, message: String)] = []

    func record(name: String, message: String) {
        items.append((name: name, message: message))
    }

    func snapshot() -> [(name: String, message: String)] { items }
}

private actor NetworkRemovalGate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

final class GroupRemovalFlowTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-group-removal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeContainer(name: String, group: String) -> LocalContainer {
        var container = LocalContainer(name: name, imageReference: "nginx:alpine")
        container.groupID = group
        return container
    }

    func testDeleteGroupWithMembersRemovesGroupLocallyAndSchedulesNetworkInBackground() async throws {
        let store = LocalStore(root: root)
        try store.prepare()
        let closingGroup = LocalGroup(name: "Группа")
        let otherGroup = LocalGroup(name: "Другая")
        try store.saveGroups([closingGroup, otherGroup])
        let itTools = makeContainer(name: "it-tools", group: "Группа")
        let dozzle = makeContainer(name: "dozzle", group: "Группа")
        let outsider = makeContainer(name: "nginx", group: "Другая")
        try store.saveContainers([itTools, dozzle, outsider])

        // Так deleteContainersInBackground(rows, closingGroups: ["Группа"]) убирает
        // участников и саму группу локально, не обращаясь к Docker.
        let local = GroupRemovalFlow.removeLocally(
            containers: [itTools, dozzle, outsider],
            removingIDs: [itTools.id, dozzle.id],
            groups: [closingGroup, otherGroup],
            closingGroups: ["Группа"]
        )
        XCTAssertEqual(local.containers.map(\.name), ["nginx"])
        XCTAssertEqual(local.groups, [otherGroup])
        XCTAssertEqual(local.removedGroupNames, ["Группа"])

        // groups.json и containers.json обновляются сразу, до удаления сети.
        try store.saveContainers(local.containers)
        try store.saveGroups(local.groups)
        XCTAssertEqual(try store.groups().map(\.name), ["Другая"])
        XCTAssertEqual(try store.containers().map(\.name), ["nginx"])

        // Сеть группы удаляется в фоне: вызов планирования возвращается сразу,
        // даже пока removeNetwork заблокирован медленным Docker.
        let gate = NetworkRemovalGate()
        let recorder = NetworkRemovalRecorder()
        let networkNames = GroupRemovalFlow.networkGroupNamesToRemove(
            dockerReady: true,
            closingGroups: local.removedGroupNames
        ).map { "stead-\($0)" }
        let task = GroupRemovalFlow.scheduleNetworkRemoval(
            networkNames: networkNames,
            remove: { network in
                await recorder.recordStart(network)
                await gate.wait()
                await recorder.recordFinish(network)
                return nil
            }
        )

        // Вызывающий код уже продолжает работу: сеть начала удаляться в фоне,
        // но её удаление ещё не завершено.
        for _ in 0..<100 {
            if await recorder.snapshot().started == ["stead-Группа"] { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let inFlight = await recorder.snapshot()
        XCTAssertEqual(inFlight.started, ["stead-Группа"])
        XCTAssertTrue(
            inFlight.finished.isEmpty,
            "UI-путь удаления группы не ждёт завершения удаления сети"
        )
        XCTAssertEqual(try store.groups().map(\.name), ["Другая"])

        await gate.open()
        await task.value
        let completed = await recorder.snapshot()
        XCTAssertEqual(completed.finished, ["stead-Группа"])
    }

    func testDeleteEmptyGroupRemovesLocallyAndItsNetworkIsBackgrounded() {
        let closing = LocalGroup(name: "Пустая")
        let other = LocalGroup(name: "Другая")
        let local = GroupRemovalFlow.removeLocally(
            containers: [],
            removingIDs: [],
            groups: [closing, other],
            closingGroups: ["Пустая"]
        )
        XCTAssertEqual(local.groups, [other])
        XCTAssertEqual(local.removedGroupNames, ["Пустая"])
        XCTAssertEqual(
            GroupRemovalFlow.networkGroupNamesToRemove(dockerReady: true, closingGroups: ["Пустая"]),
            ["Пустая"],
            "deleteGroup планирует удаление сети в фоне, а не ждёт её"
        )
        XCTAssertEqual(
            GroupRemovalFlow.networkGroupNamesToRemove(dockerReady: false, closingGroups: ["Пустая"]),
            [],
            "при выключенном Docker сеть удалять негде"
        )
    }

    func testNetworkScheduledOnEarlyReturnWhenGroupHasNoDockerIDsYet() {
        // Группа с участниками, которые ещё не созданы в Docker: dockerID пуст,
        // но сеть группы в готовом Docker могла остаться — её тоже планируем
        // удалить в фоне на раннем выходе deleteContainersInBackground.
        XCTAssertEqual(
            GroupRemovalFlow.networkGroupNamesToRemove(
                dockerReady: true,
                closingGroups: ["Группа", "", "Группа", "Другая"]
            ),
            ["Группа", "Другая"],
            "уникальные непустые имена сохраняются для фонового удаления сетей"
        )
    }

    func testScheduledNetworkFailureIsReportedWithoutBlockingCaller() async {
        let failures = NetworkFailureRecorder()
        let task = GroupRemovalFlow.scheduleNetworkRemoval(
            networkNames: ["stead-Группа"],
            remove: { _ in "сеть занята контейнером" },
            onFailure: { name, message in
                await failures.record(name: name, message: message)
            }
        )
        await task.value
        let recorded = await failures.snapshot()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.name, "stead-Группа")
        XCTAssertEqual(recorded.first?.message, "сеть занята контейнером")
    }
}
