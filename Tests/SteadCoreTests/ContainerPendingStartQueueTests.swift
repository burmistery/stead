// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ContainerPendingStartQueueTests: XCTestCase {
    func testSequentialStartsAreKeptInOrder() {
        var queue = ContainerPendingStartQueue()
        queue.enqueue(key: "local-it-tools", rowID: "row-it-tools")
        queue.enqueue(key: "local-memos", rowID: "row-memos")

        XCTAssertEqual(queue.items.map(\.key), ["local-it-tools", "local-memos"])
        XCTAssertEqual(queue.removeFirst()?.key, "local-it-tools")
        XCTAssertEqual(queue.first?.key, "local-memos")
        XCTAssertEqual(queue.removeFirst()?.key, "local-memos")
        XCTAssertTrue(queue.isEmpty)
    }

    func testDuplicateStartForSameRowOrKeyIsIgnored() {
        var queue = ContainerPendingStartQueue()
        queue.enqueue(key: "local-it-tools", rowID: "row-it-tools")
        queue.enqueue(key: "local-it-tools", rowID: "row-it-tools")
        queue.enqueue(key: "local-it-tools", rowID: "row-it-tools-2")
        queue.enqueue(key: "local-other", rowID: "row-it-tools")

        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.first?.key, "local-it-tools")
    }

    func testMatchesRowByRowIDOrLocalOrDockerID() {
        var queue = ContainerPendingStartQueue()
        queue.enqueue(key: "local-memos", rowID: "row-memos")

        XCTAssertTrue(queue.contains(rowID: "row-memos", keys: [nil, nil]))
        XCTAssertTrue(queue.contains(rowID: "other", keys: ["local-memos", nil]))
        XCTAssertTrue(queue.contains(rowID: "other", keys: [nil, "local-memos"]))
        XCTAssertFalse(queue.contains(rowID: "other", keys: ["local-it-tools", "docker-it-tools"]))
    }

    func testCancelRemovesOnlySelectedContainer() {
        var queue = ContainerPendingStartQueue()
        queue.enqueue(key: "local-it-tools", rowID: "row-it-tools")
        queue.enqueue(key: "local-memos", rowID: "row-memos")

        queue.remove(rowID: "row-it-tools", keys: ["local-it-tools", nil, "row-it-tools"])

        XCTAssertEqual(queue.items.map(\.key), ["local-memos"])
    }

    func testFailedEngineClearsWholeQueue() {
        var queue = ContainerPendingStartQueue()
        queue.enqueue(key: "local-it-tools", rowID: "row-it-tools")
        queue.enqueue(key: "local-memos", rowID: "row-memos")

        queue.removeAll()

        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.first)
    }
}
