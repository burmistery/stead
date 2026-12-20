import Foundation

/// Учёт автозапуска приложений за один запуск процесса Stead.
/// Кандидаты отбираются один раз (после загрузки локальных записей):
/// локальные приложения с `autoStart == true`, не остановленные вручную
/// в этом сеансе; повторный вызов в том же сеансе ничего не запускает.
public struct ContainerAutoStartTracker: Equatable, Sendable {
    public private(set) var didScheduleAtLaunch = false
    public private(set) var scheduledIDs: Set<String> = []
    public private(set) var manuallyStoppedIDs: Set<String> = []

    public init() {}

    /// Отобрать кандидатов на автозапуск и запомнить их как запланированные.
    /// Повторный вызов в том же сеансе возвращает пустой список.
    public mutating func candidates(from containers: [LocalContainer]) -> [LocalContainer] {
        guard !didScheduleAtLaunch else { return [] }
        didScheduleAtLaunch = true
        let selected = containers.filter { container in
            container.autoStart
                && !scheduledIDs.contains(container.id)
                && !manuallyStoppedIDs.contains(container.id)
        }
        scheduledIDs.formUnion(selected.map(\.id))
        return selected
    }

    /// Пометить приложение вручную остановленным в этом сеансе: после этого
    /// автозапуск его не поднимает.
    public mutating func markManuallyStopped(localID: String?) {
        guard let localID, !localID.isEmpty else { return }
        manuallyStoppedIDs.insert(localID)
    }

    public func isManuallyStopped(localID: String) -> Bool {
        manuallyStoppedIDs.contains(localID)
    }
}
