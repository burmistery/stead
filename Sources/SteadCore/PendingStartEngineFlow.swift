// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делать с отложенными запусками, пока ядро выключено.
///
/// При выключенной ВМ образ сначала готовится на iPhone (OCI-расклад в
/// `Store/oci` и раскладка в containerd на `images.img`), и только потом
/// включается ядро: иначе гость пошёл бы в реестр сам, под TCI и без прогресса
/// в интерфейсе. Поэтому ядро поднимается, лишь когда образы всех отложенных
/// запусков уже на устройстве; пока чего-то не хватает — начинаем готовить
/// следующий образ, а если скачивание уже идёт, ждём его окончания.
public enum PendingStartEngineFlow {
    /// Отложенный запуск: какой образ ему нужен и готов ли он на устройстве.
    public struct Pending: Equatable, Sendable {
        /// Ссылка на образ (`nextcloud:29`); пустая — у строки нет образа.
        public let reference: String
        /// Образ уже на устройстве (OCI-расклад или известный Docker образ).
        public let imageReady: Bool
        /// Образ уже пробовали скачать при выключенной ВМ, и это не удалось
        /// или было отменено: сами заново не тянем (повтор — по ▶).
        public let blocked: Bool

        public init(reference: String, imageReady: Bool, blocked: Bool = false) {
            self.reference = reference
            self.imageReady = imageReady
            self.blocked = blocked
        }
    }

    public enum Action: Equatable, Sendable {
        /// Ничего не делаем: запускать нечего либо ждём идущее скачивание.
        case wait
        /// Все образы на устройстве — можно включать ядро.
        case startEngine
        /// Сначала скачать/разложить этот образ на iPhone.
        case prepareImage(String)
    }

    public static func decide(_ pending: [Pending], downloadActive: Bool) -> Action {
        guard !pending.isEmpty else { return .wait }
        if downloadActive { return .wait }
        if let missing = pending.first(where: { !$0.imageReady && !$0.blocked && !$0.reference.isEmpty }) {
            return .prepareImage(missing.reference)
        }
        if pending.allSatisfy({ $0.reference.isEmpty || $0.imageReady }) {
            return .startEngine
        }
        return .wait
    }
}
