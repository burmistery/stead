import XCTest
@testable import SteadCore

final class ContainerStartFlowTests: XCTestCase {
    func testCreateStartFlowWhenVMOffAndImageMissing() {
        var snapshot = ContainerStartSnapshot(
            localState: .pending,
            imageKnown: false,
            imageTried: false,
            canStart: true
        )
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .downloadImage)

        snapshot.imageTried = true
        snapshot.operationBusy = true
        snapshot.imageDownloadActive = true
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .wait)

        snapshot.operationBusy = false
        snapshot.imageDownloadActive = false
        snapshot.canStart = true
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .requestStart)

        snapshot.startRequested = true
        snapshot.isStarting = true
        snapshot.canStart = false
        snapshot.pendingStartForContainer = true
        snapshot.busy = true
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .wait)

        snapshot.busy = false
        snapshot.dockerSyncing = true
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .wait)

        snapshot.dockerSyncing = false
        snapshot.pendingStartForContainer = false
        snapshot.isStarting = false
        snapshot.hasDockerID = true
        snapshot.canStart = true
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .requestStart)

        snapshot.localState = .running
        snapshot.rowRunning = true
        snapshot.canStart = false
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .done)
    }

    func testFlowSkipsDownloadWhenImageAlreadyInDocker() {
        let snapshot = ContainerStartSnapshot(
            localState: .created,
            hasDockerID: true,
            imageKnown: false,
            canStart: true
        )
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .requestStart)
    }

    func testFlowReportsLocalAndEngineFailures() {
        let localFailure = ContainerStartSnapshot(localState: .failed, localError: "образ не скачался")
        XCTAssertEqual(ContainerStartFlow.next(localFailure), .fail("образ не скачался"))

        let engineFailure = ContainerStartSnapshot(
            operationBusy: false,
            localState: .pending,
            canStart: true,
            engineFailed: "ВМ не запустилась"
        )
        XCTAssertEqual(ContainerStartFlow.next(engineFailure), .fail("ВМ не запустилась"))

        let downloadFailure = ContainerStartSnapshot(
            operationBusy: false,
            imageDownloadActive: false,
            localState: .pending,
            imageTried: true,
            canStart: true,
            operationError: "нет сети"
        )
        XCTAssertEqual(ContainerStartFlow.next(downloadFailure), .fail("нет сети"))
    }

    /// Отмена во время скачивания/распаковки или запуска: цикл запуска после
    /// создания выходит и больше не просит скачать образ или запустить
    /// контейнер (раньше отмена тут же перезапускала скачивание/запуск).
    func testCancelledStartStopsFlowInsteadOfRestarting() {
        var snapshot = ContainerStartSnapshot(
            localState: .pending,
            imageKnown: false,
            imageTried: true,
            canStart: true,
            cancelled: true
        )
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .cancelled)

        // Отмена сильнее занятости/ожидания скачивания и ожидания запуска.
        snapshot.operationBusy = true
        snapshot.imageDownloadActive = true
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .cancelled)

        snapshot.startRequested = true
        snapshot.operationBusy = false
        snapshot.imageDownloadActive = false
        snapshot.isStarting = false
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .cancelled)

        // Если контейнер уже реально запущен, это успех, а не отмена.
        snapshot.localState = .running
        snapshot.rowRunning = true
        XCTAssertEqual(ContainerStartFlow.next(snapshot), .done)
    }
}
