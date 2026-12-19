// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import OCIKit

/// Состояние скачивания образов для гейта запуска контейнеров. Ссылки
/// сравниваются по правилам Docker (`nginx` == `nginx:latest`), поэтому
/// кнопка «Запустить» блокируется для контейнера с тем же образом.
public enum ImageDownloadState {
    public static func started(_ reference: String) -> Set<String> {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? [] : [trimmed]
    }

    public static func add(_ reference: String, active: inout Set<String>) {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !isDownloading(trimmed, in: active) {
            active.insert(trimmed)
        }
    }

    public static func finish(_ reference: String, active: inout Set<String>) {
        active = active.filter { !ImageName.same($0, reference) }
    }

    public static func clear(active: inout Set<String>) {
        active.removeAll()
    }

    public static func isDownloading(_ reference: String, in active: Set<String>) -> Bool {
        let raw = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        return active.contains { ImageName.same($0, raw) }
    }
}
