import Foundation

/// План фонового удаления строк списка контейнеров: какие локальные записи
/// убрать, какие dockerID удалить и какие группы затронуты.
public struct ContainerDeletionPlan: Equatable, Sendable {
    public var localIDs: Set<String>
    public var dockerIDs: [String]
    public var affectedGroups: Set<String>
    public var remainingLocal: [LocalContainer]

    public init(
        localIDs: Set<String> = [],
        dockerIDs: [String] = [],
        affectedGroups: Set<String> = [],
        remainingLocal: [LocalContainer] = []
    ) {
        self.localIDs = localIDs
        self.dockerIDs = dockerIDs
        self.affectedGroups = affectedGroups
        self.remainingLocal = remainingLocal
    }
}

/// Правила фонового удаления контейнеров, общие для UI-строк и очереди iPhone.
public enum ContainerDeletionFlow {
    /// Строка без `localID` (контейнер только из Docker) не имеет локальной
    /// записи, но её `dockerID` MUST попадать в план удаления: иначе удаление
    /// из деталей/формы молча ничего не делает для Docker-only строки.
    public static func plan(rows: [ContainerRow], local: [LocalContainer]) -> ContainerDeletionPlan {
        var localIDs = Set<String>()
        var dockerIDs: [String] = []
        for row in rows {
            if let localID = row.localID { localIDs.insert(localID) }
            if let dockerID = row.dockerID, !dockerID.isEmpty, !dockerIDs.contains(dockerID) {
                dockerIDs.append(dockerID)
            }
        }
        var affectedGroups = Set<String>()
        for container in local where localIDs.contains(container.id) {
            if let group = container.groupID { affectedGroups.insert(group) }
        }
        let remainingLocal = local.filter { !localIDs.contains($0.id) }
        return ContainerDeletionPlan(
            localIDs: localIDs,
            dockerIDs: dockerIDs,
            affectedGroups: affectedGroups,
            remainingLocal: remainingLocal
        )
    }

    /// Добавить dockerID в очередь отложенного удаления. Тома помечаются к
    /// удалению только при явном `removeVolumes`.
    public static func queueingPendingDeletes(
        _ pending: PendingDeletes,
        dockerIDs: [String],
        removeVolumes: Bool
    ) -> PendingDeletes {
        var updated = pending
        for id in dockerIDs {
            if !updated.containerIDs.contains(id) { updated.containerIDs.append(id) }
            if removeVolumes, !updated.removeVolumes.contains(id) {
                updated.removeVolumes.append(id)
            }
        }
        return updated
    }

    /// Успешное удаление убирает ID из очереди, ошибка оставляет его для повтора.
    public static func applyingDeleteResult(
        _ pending: PendingDeletes,
        dockerID: String,
        succeeded: Bool
    ) -> PendingDeletes {
        guard succeeded else { return pending }
        var updated = pending
        updated.containerIDs.removeAll { $0 == dockerID }
        updated.removeVolumes.removeAll { $0 == dockerID }
        return updated
    }
}
