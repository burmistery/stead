// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Смена доступа контейнера из локальной сети: локальная запись обновляется
/// на месте, без удаления и пересоздания контейнера в Docker.
public struct ContainerLanAccessChange: Equatable, Sendable {
    public var containers: [LocalContainer]
    public var changed: Bool

    public init(containers: [LocalContainer], changed: Bool) {
        self.containers = containers
        self.changed = changed
    }
}

public enum ContainerLanAccessFlow {
    /// Обновить только `lanAccess` у записи с указанным локальным идентификатором.
    /// Пустой `localID` или отсутствие записи — `changed == false`, список не меняется.
    public static func applying(
        enabled: Bool,
        localID: String,
        to containers: [LocalContainer]
    ) -> ContainerLanAccessChange {
        guard !localID.isEmpty,
              let index = containers.firstIndex(where: { $0.id == localID }) else {
            return ContainerLanAccessChange(containers: containers, changed: false)
        }
        var list = containers
        list[index].lanAccess = enabled
        return ContainerLanAccessChange(containers: list, changed: true)
    }

    /// Адрес привязки проброса портов на устройстве: `0.0.0.0` для доступа из
    /// локальной сети, `127.0.0.1` — только с устройства.
    public static func bindAddress(lanAccess: Bool) -> String {
        lanAccess ? "0.0.0.0" : "127.0.0.1"
    }

    /// Адрес привязки с учётом группового переключателя (он приоритетнее).
    public static func bindAddress(individual: Bool, group: LocalGroup?) -> String {
        bindAddress(lanAccess: ContainerNetworkAccess.effective(individual: individual, group: group))
    }
}
