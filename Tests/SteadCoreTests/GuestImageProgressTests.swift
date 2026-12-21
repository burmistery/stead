// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
import DockerAPIKit
@testable import SteadCore

final class GuestImageProgressTests: XCTestCase {
    func testUnpackCountsParsedFromAgentStatus() {
        let counts = GuestImageProgressPolicy.unpackCounts(
            from: "распаковываю слои: 3 из 22, прошло 1:05, ~осталось 4:10"
        )
        XCTAssertEqual(counts?.done, 3)
        XCTAssertEqual(counts?.total, 22)
        XCTAssertNil(GuestImageProgressPolicy.unpackCounts(from: "распаковываю слои"))
    }

    func testDownloadPhaseUsesPartOfBarAndKeepsDownloadStatus() {
        let value = DockerPullProgress(
            downloadedBytes: 500,
            totalBytes: 1_000,
            fraction: 0.5,
            layersDone: 1,
            layersKnown: 2,
            statusText: "скачиваю слой"
        )
        let display = GuestImageProgressPolicy.display(value, reference: "nextcloud:latest")
        XCTAssertFalse(display.isUnpacking)
        XCTAssertEqual(display.progress.fraction, 0.2, accuracy: 0.0001)
        XCTAssertEqual(display.progress.layersDone, 1)
        XCTAssertEqual(display.progress.layersKnown, 2)
        XCTAssertEqual(display.progress.statusText, "скачиваю слой")
        XCTAssertEqual(display.operationStage, "скачиваю nextcloud:latest")
    }

    func testUnpackPhaseAdvancesBarByLayerCount() {
        let value = DockerPullProgress(
            downloadedBytes: 1_000,
            totalBytes: 1_000,
            fraction: 0.99,
            layersDone: 2,
            layersKnown: 2,
            statusText: "распаковываю слои: 3 из 22, прошло 0:45"
        )
        let display = GuestImageProgressPolicy.display(value, reference: "home-assistant:stable")
        XCTAssertTrue(display.isUnpacking)
        XCTAssertEqual(display.unpacked, 3)
        XCTAssertEqual(display.unpackTotal, 22)
        XCTAssertEqual(display.progress.layersDone, 3)
        XCTAssertEqual(display.progress.layersKnown, 22)
        XCTAssertEqual(
            display.progress.fraction,
            GuestImageProgressPolicy.downloadShare
                + (1 - GuestImageProgressPolicy.downloadShare) * 3.0 / 22.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(display.operationStage, "распаковываю home-assistant:stable")
    }

    func testUnpackWithoutCountsStillMarksPhase() {
        let value = DockerPullProgress(statusText: "слои скачаны, распаковываю")
        let display = GuestImageProgressPolicy.display(value, reference: "alpine:3")
        XCTAssertTrue(display.isUnpacking)
        XCTAssertEqual(display.progress.fraction, GuestImageProgressPolicy.downloadShare, accuracy: 0.0001)
        XCTAssertEqual(
            GuestImageProgressPolicy.unpackStartLog(reference: "alpine:3", display: display),
            "образ alpine:3: слои скачаны, распаковываю"
        )
    }

    func testLayersWordAgreesWithNumber() {
        XCTAssertEqual(GuestImageProgressPolicy.layersWord(1), "слой")
        XCTAssertEqual(GuestImageProgressPolicy.layersWord(3), "слоя")
        XCTAssertEqual(GuestImageProgressPolicy.layersWord(5), "слоёв")
        XCTAssertEqual(GuestImageProgressPolicy.layersWord(11), "слоёв")
        XCTAssertEqual(GuestImageProgressPolicy.layersWord(22), "слоя")
    }

    func testUnpackStartLogReportsLayerTotal() {
        let value = DockerPullProgress(statusText: "распаковываю слои: 0 из 22, прошло 0:00")
        let display = GuestImageProgressPolicy.display(value, reference: "home-assistant/home-assistant:stable")
        XCTAssertEqual(
            GuestImageProgressPolicy.unpackStartLog(
                reference: "home-assistant/home-assistant:stable",
                display: display
            ),
            "образ home-assistant/home-assistant:stable: слои скачаны, распаковываю 22 слоя"
        )
    }
}
