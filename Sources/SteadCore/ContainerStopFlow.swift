// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Состояние строки и движка для решения «можно ли остановить».
/// Гейт остановки не зависит от `operationBusy`, `busy` и `dockerSyncing`:
/// остановка работающего контейнера доступна всегда, пока готов Docker, а
/// запускающийся контейнер можно отменить на любом этапе (в том числе во
/// время скачивания образа, синхронизации или запуска ВМ).
public struct ContainerStopSnapshot: Equatable, Sendable {
    public var isStarting: Bool
    public var rowRunning: Bool
    public var hasDockerID: Bool
    public var engineReady: Bool
    public var busy: Bool
    public var operationBusy: Bool
    public var dockerSyncing: Bool
    public var imageDownloadActive: Bool

    public init(
        isStarting: Bool = false,
        rowRunning: Bool = false,
        hasDockerID: Bool = false,
        engineReady: Bool = false,
        busy: Bool = false,
        operationBusy: Bool = false,
        dockerSyncing: Bool = false,
        imageDownloadActive: Bool = false
    ) {
        self.isStarting = isStarting
        self.rowRunning = rowRunning
        self.hasDockerID = hasDockerID
        self.engineReady = engineReady
        self.busy = busy
        self.operationBusy = operationBusy
        self.dockerSyncing = dockerSyncing
        self.imageDownloadActive = imageDownloadActive
    }
}

public enum ContainerStopGate: Equatable, Sendable {
    case unavailable
    case cancelStart
    case cancelStartAndStop(takeOperationBusy: Bool)
    case stopContainer(takeOperationBusy: Bool)

    public var isAllowed: Bool {
        self != .unavailable
    }

    /// Забирает ли остановка общий флаг операции (`operationBusy`/этап).
    /// Если другая операция уже идёт, остановка её не перетирает.
    public var takesOperationBusy: Bool {
        switch self {
        case .unavailable, .cancelStart: return false
        case .cancelStartAndStop(let take), .stopContainer(let take): return take
        }
    }
}

public enum ContainerStopFlow {
    /// Остановка сама выставляет `operationBusy`/этап, только когда никакая
    /// другая операция (скачивание, синхронизация, запуск ВМ) не идёт.
    public static func takesOperationBusy(
        busy: Bool,
        operationBusy: Bool,
        dockerSyncing: Bool
    ) -> Bool {
        !operationBusy && !busy && !dockerSyncing
    }

    public static func gate(_ snapshot: ContainerStopSnapshot) -> ContainerStopGate {
        let s = snapshot
        let takeBusy = takesOperationBusy(
            busy: s.busy,
            operationBusy: s.operationBusy,
            dockerSyncing: s.dockerSyncing
        ) && !s.imageDownloadActive
        if s.isStarting {
            if s.rowRunning, s.hasDockerID, s.engineReady {
                return .cancelStartAndStop(takeOperationBusy: takeBusy)
            }
            return .cancelStart
        }
        guard s.rowRunning, s.hasDockerID, s.engineReady else { return .unavailable }
        return .stopContainer(takeOperationBusy: takeBusy)
    }
}

/// Что делать с ВМ после успешной остановки контейнера.
public enum ContainerEngineStopDecision: Equatable, Sendable {
    case none
    case cancelDeferred
    case stopNow
    case deferStop
}

/// Переход по живому списку контейнеров этого запуска ВМ: был ли запущен
/// хотя бы один контейнер и остался ли он запущен сейчас.
public enum ContainerRunningTransition: Equatable, Sendable {
    case idle
    case runningObserved
    case lastRunningStopped
}

public enum ContainerEngineStopFlow {
    /// Решение о выключении ВМ по живому списку Docker. Триггер только на
    /// переходе «в этом запуске ВМ уже видели запущенный контейнер → сейчас
    /// запущенных нет»: пустой список при старте ВМ и повторный пустой список
    /// после сброса трекера выключение не запускают.
    public static func runningTransition(
        sawRunning: Bool,
        anyRunning: Bool
    ) -> ContainerRunningTransition {
        if anyRunning { return .runningObserved }
        return sawRunning ? .lastRunningStopped : .idle
    }

    /// Если в Docker остались запущенные контейнеры — ВМ не трогаем.
    /// Если пользователь уже поставил в очередь новый запуск — отложенное
    /// выключение отменяется. Если идёт другая операция (скачивание образа,
    /// синхронизация, запуск ВМ) — выключение ВМ откладывается до её конца.
    public static func afterStop(
        anyRunning: Bool,
        busy: Bool,
        operationBusy: Bool,
        dockerSyncing: Bool,
        imageDownloadActive: Bool,
        pendingStart: Bool
    ) -> ContainerEngineStopDecision {
        if anyRunning { return .none }
        if pendingStart { return .cancelDeferred }
        if busy || operationBusy || dockerSyncing || imageDownloadActive {
            return .deferStop
        }
        return .stopNow
    }
}

/// Проверки гонки запуска и остановки: старая фоновая попытка запуска не
/// должна стартовать контейнер после отмены и не должна трогать новую попытку.
public enum ContainerStartAttemptFlow {
    /// Можно ли переходить к `startContainer` в Docker: попытка ещё жива и
    /// не идёт синхронизация, которая может пересоздать запись.
    public static func canBeginInDocker(attemptActive: Bool, dockerSyncing: Bool) -> Bool {
        attemptActive && !dockerSyncing
    }

    /// После подготовки образа (скачивания) старая попытка продолжает запуск,
    /// только если её не отменили кнопкой «Остановить».
    public static func shouldContinueAfterImagePreparation(attemptActive: Bool) -> Bool {
        attemptActive
    }

    /// Отложенный запуск продолжается, только когда попытка жива, движок
    /// готов и никакая другая операция/скачивание образа не идёт.
    public static func canContinuePendingStart(
        attemptActive: Bool,
        pendingStart: Bool,
        engineReady: Bool,
        busy: Bool,
        operationBusy: Bool,
        dockerSyncing: Bool,
        imageDownloadActive: Bool
    ) -> Bool {
        attemptActive && pendingStart && engineReady && !busy && !operationBusy
            && !dockerSyncing && !imageDownloadActive
    }

    /// Если Docker всё-таки успел запустить контейнер после отмены, его надо
    /// погасить — но только когда не появилась новая попытка запуска.
    public static func shouldStopAfterCancelledLateStart(
        attemptActive: Bool,
        hasNewerAttempt: Bool
    ) -> Bool {
        !attemptActive && !hasNewerAttempt
    }
}
