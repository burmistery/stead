// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ContainerStopFlowTests: XCTestCase {
    func testStopGateAllowsRunningContainerDuringImageDownloadAndSyncAndEngineStart() {
        let downloading = ContainerStopSnapshot(
            rowRunning: true,
            hasDockerID: true,
            engineReady: true,
            operationBusy: true,
            imageDownloadActive: true
        )
        let downloadingGate = ContainerStopFlow.gate(downloading)
        XCTAssertTrue(downloadingGate.isAllowed)
        XCTAssertEqual(downloadingGate, .stopContainer(takeOperationBusy: false))
        XCTAssertFalse(
            downloadingGate.takesOperationBusy,
            "остановка во время скачивания образа не перетирает operationBusy/этап скачивания"
        )

        let downloadingWithoutFlag = ContainerStopSnapshot(
            rowRunning: true,
            hasDockerID: true,
            engineReady: true,
            imageDownloadActive: true
        )
        XCTAssertEqual(
            ContainerStopFlow.gate(downloadingWithoutFlag),
            .stopContainer(takeOperationBusy: false),
            "скачивание образа само по себе запрещает забирать operationBusy"
        )

        let syncing = ContainerStopSnapshot(
            rowRunning: true,
            hasDockerID: true,
            engineReady: true,
            dockerSyncing: true
        )
        let syncingGate = ContainerStopFlow.gate(syncing)
        XCTAssertEqual(syncingGate, .stopContainer(takeOperationBusy: false))
        XCTAssertTrue(syncingGate.isAllowed)

        let engineStarting = ContainerStopSnapshot(
            rowRunning: true,
            hasDockerID: true,
            engineReady: true,
            busy: true
        )
        XCTAssertEqual(
            ContainerStopFlow.gate(engineStarting),
            .stopContainer(takeOperationBusy: false)
        )
    }

    func testStopGateCancelsStartingContainerAtAnyStage() {
        let queuedWhileVMBooting = ContainerStopSnapshot(
            isStarting: true,
            rowRunning: false,
            hasDockerID: true,
            engineReady: false,
            busy: true
        )
        XCTAssertEqual(ContainerStopFlow.gate(queuedWhileVMBooting), .cancelStart)
        XCTAssertTrue(ContainerStopFlow.gate(queuedWhileVMBooting).isAllowed)

        let startingDuringDownload = ContainerStopSnapshot(
            isStarting: true,
            rowRunning: false,
            hasDockerID: true,
            engineReady: true,
            operationBusy: true,
            imageDownloadActive: true
        )
        XCTAssertEqual(ContainerStopFlow.gate(startingDuringDownload), .cancelStart)

        let startingDuringSync = ContainerStopSnapshot(
            isStarting: true,
            rowRunning: false,
            hasDockerID: true,
            engineReady: true,
            dockerSyncing: true
        )
        XCTAssertEqual(ContainerStopFlow.gate(startingDuringSync), .cancelStart)

        // Контейнер уже стал running, но лампа запуска ещё не снята: отменяем
        // попытку и штатно останавливаем его, не забирая чужой operationBusy.
        let startedDuringDownload = ContainerStopSnapshot(
            isStarting: true,
            rowRunning: true,
            hasDockerID: true,
            engineReady: true,
            operationBusy: true,
            imageDownloadActive: true
        )
        XCTAssertEqual(
            ContainerStopFlow.gate(startedDuringDownload),
            .cancelStartAndStop(takeOperationBusy: false)
        )
    }

    func testStopGateUnavailableWithoutDockerOrForNonRunningRow() {
        XCTAssertEqual(
            ContainerStopFlow.gate(ContainerStopSnapshot(rowRunning: true, hasDockerID: true, engineReady: false)),
            .unavailable,
            "при неготовом Docker работающий контейнер остановить нельзя"
        )
        XCTAssertEqual(
            ContainerStopFlow.gate(ContainerStopSnapshot(rowRunning: true, hasDockerID: false, engineReady: true)),
            .unavailable
        )
        XCTAssertEqual(
            ContainerStopFlow.gate(ContainerStopSnapshot(rowRunning: false, hasDockerID: true, engineReady: true)),
            .unavailable
        )
    }

    func testEngineStopDeferredDuringDownloadAndSyncThenStoppedWhenIdle() {
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: true,
                dockerSyncing: false,
                imageDownloadActive: true,
                pendingStart: false
            ),
            .deferStop,
            "остановка последнего контейнера во время скачивания образа не выключает ВМ посреди операции"
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: false,
                dockerSyncing: true,
                imageDownloadActive: false,
                pendingStart: false
            ),
            .deferStop,
            "во время синхронизации выключение ВМ откладывается"
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false,
                pendingStart: false
            ),
            .stopNow,
            "когда операций нет — ВМ выключается сразу"
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: true,
                dockerSyncing: false,
                imageDownloadActive: true,
                pendingStart: true
            ),
            .cancelDeferred,
            "новый отложенный запуск отменяет выключение ВМ"
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: true,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false,
                pendingStart: false
            ),
            .none
        )
    }

    func testStartAttemptCancelledDuringImagePreparationOrSyncNeverStartsContainer() {
        // Пока идёт скачивание образа, запуск в Docker не начинаем даже без
        // синхронизации — только после проверки, что попытка ещё жива.
        XCTAssertTrue(
            ContainerStartAttemptFlow.canBeginInDocker(attemptActive: true, dockerSyncing: false)
        )
        XCTAssertFalse(
            ContainerStartAttemptFlow.canBeginInDocker(attemptActive: true, dockerSyncing: true),
            "во время синхронизации Docker не стартуем"
        )
        XCTAssertFalse(
            ContainerStartAttemptFlow.shouldContinueAfterImagePreparation(attemptActive: false),
            "если остановка отменила запуск во время скачивания образа, startContainer не вызывается"
        )
        XCTAssertTrue(
            ContainerStartAttemptFlow.shouldContinueAfterImagePreparation(attemptActive: true)
        )

        // Отложенный запуск, снятый кнопкой остановки, не возобновляется ни
        // после запуска ВМ, ни после синхронизации, ни после скачивания образа.
        XCTAssertFalse(
            ContainerStartAttemptFlow.canContinuePendingStart(
                attemptActive: false,
                pendingStart: true,
                engineReady: true,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false
            )
        )
        XCTAssertFalse(
            ContainerStartAttemptFlow.canContinuePendingStart(
                attemptActive: true,
                pendingStart: true,
                engineReady: true,
                busy: true,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false
            )
        )
        XCTAssertFalse(
            ContainerStartAttemptFlow.canContinuePendingStart(
                attemptActive: true,
                pendingStart: true,
                engineReady: true,
                busy: false,
                operationBusy: true,
                dockerSyncing: false,
                imageDownloadActive: true
            )
        )
        XCTAssertTrue(
            ContainerStartAttemptFlow.canContinuePendingStart(
                attemptActive: true,
                pendingStart: true,
                engineReady: true,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false
            )
        )
    }

    func testLateStartAfterCancelStopsContainerOnlyWhenNoNewerAttempt() {
        XCTAssertTrue(
            ContainerStartAttemptFlow.shouldStopAfterCancelledLateStart(
                attemptActive: false,
                hasNewerAttempt: false
            ),
            "Docker успел запустить контейнер после отмены — его нужно погасить"
        )
        XCTAssertFalse(
            ContainerStartAttemptFlow.shouldStopAfterCancelledLateStart(
                attemptActive: false,
                hasNewerAttempt: true
            ),
            "новая попытка запуска уже идёт — старая не должна её останавливать"
        )
        XCTAssertFalse(
            ContainerStartAttemptFlow.shouldStopAfterCancelledLateStart(
                attemptActive: true,
                hasNewerAttempt: false
            )
        )
    }

    func testLastRunningContainerExitTriggersEngineStop() {
        // Был запущенный контейнер → сейчас простоев нет: это и есть повод
        // выключить ВМ (в том числе когда контейнер упал сам, в обход stopContainer).
        XCTAssertEqual(
            ContainerEngineStopFlow.runningTransition(sawRunning: true, anyRunning: false),
            .lastRunningStopped
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false,
                pendingStart: false
            ),
            .stopNow
        )
    }

    func testEmptyContainerListAtVMStartDoesNotTriggerEngineStop() {
        // На старте ВМ контейнеров нет — пустой список не должен выключать ядро.
        XCTAssertEqual(
            ContainerEngineStopFlow.runningTransition(sawRunning: false, anyRunning: false),
            .idle
        )
        // Ручной механизм остановки не ломается: с запущенными контейнерами
        // ВМ не выключается.
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: true,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false,
                pendingStart: false
            ),
            .none
        )
    }

    func testRemainingRunningContainerKeepsEngineRunning() {
        // Пока в живом списке есть хоть один запущенный контейнер, перехода к
        // «последний остановлен» нет, и ВМ не выключается.
        XCTAssertEqual(
            ContainerEngineStopFlow.runningTransition(sawRunning: true, anyRunning: true),
            .runningObserved
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.runningTransition(sawRunning: false, anyRunning: true),
            .runningObserved
        )
        // После срабатывания трекер сбрасывается: повторный пустой список не
        // даёт повторного перехода и не дёргает выключение.
        XCTAssertEqual(
            ContainerEngineStopFlow.runningTransition(sawRunning: false, anyRunning: false),
            .idle
        )
    }

    func testManualStoppedContainerStillUsesSameStopDecision() {
        // Ручная остановка в stopContainer по-прежнему вызывает afterStop:
        // последний контейнер — stopNow, занятая операция — deferStop, новый
        // запуск — cancelDeferred. Поведение не изменилось.
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false,
                pendingStart: false
            ),
            .stopNow
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: true,
                dockerSyncing: false,
                imageDownloadActive: false,
                pendingStart: false
            ),
            .deferStop
        )
        XCTAssertEqual(
            ContainerEngineStopFlow.afterStop(
                anyRunning: false,
                busy: false,
                operationBusy: false,
                dockerSyncing: false,
                imageDownloadActive: false,
                pendingStart: true
            ),
            .cancelDeferred
        )
    }
}
