import Foundation

/// План очистки данных приложения: какие тома принадлежат контейнеру и
/// могут быть удалены, не задев данные других приложений.
public enum ContainerDataClear {
    /// Имена томов, которые нужно очистить: объединение локальных и
    /// фактических (inspect) монтирований контейнера, кроме томов, занятых
    /// другими приложениями. Результат отсортирован и без пустых имён.
    public static func volumesToRemove(
        local: [ContainerMount],
        inspected: [ContainerMount],
        usedByOthers: Set<String>
    ) -> [String] {
        var names = Set<String>()
        for mount in local where !mount.volumeName.isEmpty {
            names.insert(mount.volumeName)
        }
        for mount in inspected where !mount.volumeName.isEmpty {
            names.insert(mount.volumeName)
        }
        names.subtract(usedByOthers)
        return names.sorted()
    }

    /// Имена томов, смонтированных в другие локальные приложения.
    public static func usedByOthers(
        _ containers: [LocalContainer],
        excludingID: String
    ) -> Set<String> {
        var names = Set<String>()
        for container in containers where container.id != excludingID {
            for mount in container.mounts where !mount.volumeName.isEmpty {
                names.insert(mount.volumeName)
            }
        }
        return names
    }
}
