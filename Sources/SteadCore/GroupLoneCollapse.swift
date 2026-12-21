import Foundation

/// Участник группы, остающийся последним при её свёртке в приложение.
public struct GroupLoneMember: Equatable, Sendable {
    public let containerID: String
    public let groupName: String
    public let dockerID: String?
    public let wasRunning: Bool

    public init(containerID: String, groupName: String, dockerID: String?, wasRunning: Bool) {
        self.containerID = containerID
        self.groupName = groupName
        self.dockerID = dockerID
        self.wasRunning = wasRunning
    }
}

public struct GroupLoneCollapsePlan: Equatable, Sendable {
    /// Группы, которые остаются после свёртки (с >= 2 участниками).
    public let remainingGroups: [LocalGroup]
    /// Имена удалённых групп (0 или 1 участник).
    public let removedGroups: [String]
    /// Последние участники удалённых групп: у них нужно снять `groupID`.
    public let lastMembers: [GroupLoneMember]

    public init(remainingGroups: [LocalGroup], removedGroups: [String], lastMembers: [GroupLoneMember]) {
        self.remainingGroups = remainingGroups
        self.removedGroups = removedGroups
        self.lastMembers = lastMembers
    }
}

/// Локальная свёртка групп: групп из 0 и 1 приложения существовать не должно.
/// Чистая функция без Docker/ядра, чтобы её поведение проверялось тестами.
public enum GroupLoneCollapse {
    public static func plan(
        groups: [LocalGroup],
        containers: [LocalContainer]
    ) -> GroupLoneCollapsePlan {
        var removed: [String] = []
        var members: [GroupLoneMember] = []
        var remaining: [LocalGroup] = []
        for group in groups {
            let inGroup = containers.filter { $0.groupID == group.name }
            if inGroup.count <= 1 {
                removed.append(group.name)
                if let last = inGroup.first {
                    members.append(
                        GroupLoneMember(
                            containerID: last.id,
                            groupName: group.name,
                            dockerID: last.dockerID,
                            wasRunning: last.state == .running
                        )
                    )
                }
            } else {
                remaining.append(group)
            }
        }
        return GroupLoneCollapsePlan(
            remainingGroups: remaining,
            removedGroups: removed,
            lastMembers: members
        )
    }
}
