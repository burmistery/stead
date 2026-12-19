// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делать по явному нажатию кнопки выключения ВМ/ядра.
public enum EngineStopAction: Equatable, Sendable {
    /// Движок готов и свободен — выключаем сразу.
    case stopNow
    /// Идёт запуск/операция (ВМ стартует, синхронизация, скачивание образа) —
    /// выключение откладывается до её конца. Нажатие не должно теряться.
    case deferStop
    /// Выключать нечего (ВМ не запущена и не запускается).
    case unavailable
}

/// Решение по кнопке выключения ВМ: кнопка не должна молча игнорироваться,
/// пока идёт старт ВМ или фоновая операция.
public enum EngineStopRequestFlow {
    /// Явное выключение при работающем или запускающемся движке.
    public static func decide(
        engineReady: Bool,
        engineStarting: Bool,
        operationBusy: Bool,
        dockerSyncing: Bool,
        imageDownloadActive: Bool
    ) -> EngineStopAction {
        if engineStarting { return .deferStop }
        guard engineReady else { return .unavailable }
        if operationBusy || dockerSyncing || imageDownloadActive {
            return .deferStop
        }
        return .stopNow
    }

    /// После отмены запуска контейнера ВМ не должна оставаться включённой
    /// без запущенных контейнеров: если это была единственная причина старта
    /// ВМ, её выключаем (или откладываем выключение до готовности ВМ).
    public static func afterCancelledStart(
        anyRunning: Bool,
        otherStartsPending: Bool,
        engineReady: Bool,
        engineAliveOrStarting: Bool
    ) -> EngineStopAction {
        if anyRunning || otherStartsPending { return .unavailable }
        guard engineAliveOrStarting else { return .unavailable }
        return engineReady ? .stopNow : .deferStop
    }
}
