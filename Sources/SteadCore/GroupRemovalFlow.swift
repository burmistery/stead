// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

public struct GroupLocalRemoval: Equatable, Sendable {
    public var containers: [LocalContainer]
    public var groups: [LocalGroup]
    public var removedGroupNames: [String]

    public init(containers: [LocalContainer], groups: [LocalGroup], removedGroupNames: [String]) {
        self.containers = containers
        self.groups = groups
        self.removedGroupNames = removedGroupNames
    }
}

/// Мгновенное локальное удаление групп и отложенное удаление их сетей в Docker.
/// Группа должна исчезать из `containerGroups`/`groups.json` сразу, не дожидаясь
/// ответа Docker; сеть удаляется фоновой задачей, ошибка сети не блокирует
/// интерфейс и не возвращается вызывающему.
public enum GroupRemovalFlow {
    /// Уникальные непустые имена групп в порядке первого упоминания.
    public static func uniqueGroupNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for name in names where !name.isEmpty {
            if seen.insert(name).inserted {
                result.append(name)
            }
        }
        return result
    }

    public static func remainingGroups(_ groups: [LocalGroup], closing: [String]) -> [LocalGroup] {
        let closingSet = Set(closing)
        return groups.filter { !closingSet.contains($0.name) }
    }

    /// Результат локального удаления участников и их групп: контейнеры-участники
    /// и группы убираются из локальных списков сразу (их можно сразу сохранить
    /// в `containers.json`/`groups.json`), а имена удалённых групп возвращаются
    /// для фонового удаления сетей.
    public static func removeLocally(
        containers: [LocalContainer],
        removingIDs: Set<String>,
        groups: [LocalGroup],
        closingGroups: [String]
    ) -> GroupLocalRemoval {
        let closing = uniqueGroupNames(closingGroups)
        let closingSet = Set(closing)
        let remainingContainers = containers.filter { !removingIDs.contains($0.id) }
        let removedGroupNames = groups.map(\.name).filter { closingSet.contains($0) }
        let remainingGroups = groups.filter { !closingSet.contains($0.name) }
        return GroupLocalRemoval(
            containers: remainingContainers,
            groups: remainingGroups,
            removedGroupNames: removedGroupNames
        )
    }

    /// Группы, чьи сети нужно удалить в фоне. Вызывается и в обычном пути
    /// удаления, и на раннем выходе, когда Docker готов, но удаляемых
    /// dockerID ещё нет (контейнеры группы только в очереди iPhone).
    public static func networkGroupNamesToRemove(
        dockerReady: Bool,
        closingGroups: [String]
    ) -> [String] {
        guard dockerReady else { return [] }
        return uniqueGroupNames(closingGroups)
    }

    /// Запустить удаление сетей в фоне и сразу вернуть `Task`. Вызывающий
    /// (UI-путь `deleteGroup`/`deleteContainersInBackground`) не ждёт сеть:
    /// медленное удаление сети Docker не задерживает исчезновение группы.
    /// Ошибка по конкретной сети передаётся в `onFailure(name, message)`.
    @discardableResult
    public static func scheduleNetworkRemoval(
        networkNames: [String],
        remove: @escaping @Sendable (String) async -> String?,
        onFailure: @escaping @Sendable (String, String) async -> Void = { _, _ in }
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            for networkName in networkNames {
                if let message = await remove(networkName) {
                    await onFailure(networkName, message)
                }
            }
        }
    }
}
