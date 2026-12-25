// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делает синхронизация с pending-записью приложения: создать контейнер,
/// скачать его образ или оставить запись ждать явного запуска.
public enum ContainerSyncImageAction: Equatable, Sendable {
    /// Образ уже в Docker — создать контейнер.
    case create
    /// Явный запуск (▶ или запуск группы) — скачать образ и создать контейнер.
    case prepareImage
    /// Полная синхронизация — образ не скачивать, запись остаётся pending.
    case wait
}

/// Образы приложений скачиваются только по явному запуску: полная
/// синхронизация (запуск ВМ, удаление образа, готовность образа)
/// не скачивает чужие образы из реестра.
public enum ContainerSyncFlow {
    public static func pendingImageAction(
        imageExistsInDocker: Bool,
        explicitStart: Bool
    ) -> ContainerSyncImageAction {
        if imageExistsInDocker { return .create }
        return explicitStart ? .prepareImage : .wait
    }
}
