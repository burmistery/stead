// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import DockerAPIKit
import OCIKit

/// Кэш последнего известного списка образов Docker на устройстве.
///
/// Нужен, чтобы «Библиотека» и «Хранилище» показывали установленные образы
/// без запущенного Docker. Удаление образа (или приложения на нём) обязано
/// убирать строку и из кэша: иначе удалённый образ остаётся на экране до
/// первого ответа Docker после запуска ядра.
public enum DockerImageCache {
    /// Убрать образы с указанными `id` или ссылками (`ImageName.same`).
    /// Пустые `ids` и `references` — кэш не меняется.
    public static func removing(
        _ images: [DockerImage],
        ids: Set<String>,
        references: [String]
    ) -> [DockerImage] {
        guard !ids.isEmpty || !references.isEmpty else { return images }
        return images.filter { image in
            if ids.contains(image.id) { return false }
            return !image.references.contains { reference in
                references.contains { ImageName.same(reference, $0) }
            }
        }
    }
}
