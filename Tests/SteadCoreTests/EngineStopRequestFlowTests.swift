// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class EngineStopRequestFlowTests: XCTestCase {

    func testIdleReadyEngineStopsImmediately() {
        XCTAssertEqual(
            EngineStopRequestFlow.decide(
                engineReady: true,
                engineStarting: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false
            ),
            .stopNow
        )
    }

    func testStopDuringVMStartIsDeferredNotIgnored() {
        // Баг: нажатие «Выключить» во время старта ВМ (8 с до Docker)
        // молча терялось, ВМ оставалась включённой.
        XCTAssertEqual(
            EngineStopRequestFlow.decide(
                engineReady: false,
                engineStarting: true,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false
            ),
            .deferStop
        )
        XCTAssertEqual(
            EngineStopRequestFlow.decide(
                engineReady: false,
                engineStarting: true,
                operationBusy: true,
                dockerSyncing: false,
                imageDownloadActive: false
            ),
            .deferStop
        )
    }

    func testStopDuringBackgroundOperationIsDeferred() {
        for (op, sync, download) in [
            (true, false, false),
            (false, true, false),
            (false, false, true),
        ] {
            XCTAssertEqual(
                EngineStopRequestFlow.decide(
                    engineReady: true,
                    engineStarting: false,
                    operationBusy: op,
                    dockerSyncing: sync,
                    imageDownloadActive: download
                ),
                .deferStop,
                "operation=\(op) sync=\(sync) download=\(download)"
            )
        }
    }

    func testStopOnStoppedEngineIsUnavailable() {
        XCTAssertEqual(
            EngineStopRequestFlow.decide(
                engineReady: false,
                engineStarting: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false
            ),
            .unavailable
        )
    }

    func testCancelledOnlyStartStopsEngineOrDefersWhileStarting() {
        // Отмена единственного запуска: ВМ, поднятая ради него, не должна
        // остаться включённой.
        XCTAssertEqual(
            EngineStopRequestFlow.afterCancelledStart(
                anyRunning: false,
                otherStartsPending: false,
                engineReady: true,
                engineAliveOrStarting: true
            ),
            .stopNow
        )
        XCTAssertEqual(
            EngineStopRequestFlow.afterCancelledStart(
                anyRunning: false,
                otherStartsPending: false,
                engineReady: false,
                engineAliveOrStarting: true
            ),
            .deferStop
        )
    }

    func testCancelledStartKeepsEngineForOtherContainers() {
        XCTAssertEqual(
            EngineStopRequestFlow.afterCancelledStart(
                anyRunning: true,
                otherStartsPending: false,
                engineReady: true,
                engineAliveOrStarting: true
            ),
            .unavailable
        )
        XCTAssertEqual(
            EngineStopRequestFlow.afterCancelledStart(
                anyRunning: false,
                otherStartsPending: true,
                engineReady: true,
                engineAliveOrStarting: true
            ),
            .unavailable
        )
        XCTAssertEqual(
            EngineStopRequestFlow.afterCancelledStart(
                anyRunning: false,
                otherStartsPending: false,
                engineReady: true,
                engineAliveOrStarting: false
            ),
            .unavailable
        )
    }
}
