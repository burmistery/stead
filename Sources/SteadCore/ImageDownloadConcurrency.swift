// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правила совместимости скачивания образа с операциями над другими
/// контейнерами: пока качается один образ, остальные контейнеры должны
/// запускаться без ожидания, если их собственный образ уже готов.
public enum ImageDownloadConcurrency {
    /// Нужно ли отложить запуск контейнера из-за скачивания образа.
    ///
    /// Ждём только в двух случаях: качается именно образ этого контейнера
    /// (его нельзя запустить до окончания раскладки) или у контейнера нет
    /// готового образа/записи в Docker, а на устройстве уже идёт другое
    /// скачивание (скачивать два образа одновременно нельзя).
    public static func waitsForImageDownload(
        reference: String,
        activeDownloads: Set<String>,
        offlineDownloadActive: Bool,
        imageKnown: Bool,
        hasDockerID: Bool
    ) -> Bool {
        if ImageDownloadState.isDownloading(reference, in: activeDownloads) {
            return true
        }
        return offlineDownloadActive && !imageKnown && !hasDockerID
    }
}
