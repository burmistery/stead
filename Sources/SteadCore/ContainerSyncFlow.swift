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
    /// Образ уже скачан на устройство в OCI-расклад, но в гостевой Docker его
    /// ещё нет: раскладка в containerd идёт только при выключенной ВМ.
    /// Второй раз из реестра образ не скачивается — движок раскладывает
    /// готовый образ (при необходимости выключив и снова включив ВМ).
    case layoutOnDevice
    /// Полная синхронизация — образ не скачивать, запись остаётся pending.
    case wait
}

/// Образы приложений скачиваются только по явному запуску: полная
/// синхронизация (запуск ВМ, удаление образа, готовность образа)
/// не скачивает чужие образы из реестра.
public enum ContainerSyncFlow {
    public static func pendingImageAction(
        imageExistsInDocker: Bool,
        imageSavedOnDevice: Bool = false,
        explicitStart: Bool
    ) -> ContainerSyncImageAction {
        if imageExistsInDocker { return .create }
        guard explicitStart else { return .wait }
        // Образ, уже лежащий в OCI-раскладе iPhone, из реестра повторно не
        // тянется: иначе гость качает тот же образ второй раз и дублирует
        // блобы на images.img.
        return imageSavedOnDevice ? .layoutOnDevice : .prepareImage
    }
}
