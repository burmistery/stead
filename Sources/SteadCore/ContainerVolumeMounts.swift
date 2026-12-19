import Foundation
import DockerAPIKit

/// Перевод томов контейнера из Docker inspect (`Mounts`) в тома приложения и
/// сохранение скрытых анонимных томов образа (`VOLUME` в Dockerfile, например
/// `/var/opt/memos` у `neosmemo/memos`) при пересоздании контейнера.
///
/// Docker сам создаёт анонимный том при первом создании контейнера с таким
/// `VOLUME`. Если при изменении контейнера снять старый контейнер и создать
/// новый без явной привязки к тому же тому, Docker заведёт новый пустой том и
/// данные пользователя потеряются. Поэтому имя такого тома из inspect нужно
/// перенести в локальную запись до удаления старого контейнера.
public enum ContainerVolumeMounts {
    /// Анонимные тома Docker получают имя из 64 шестнадцатеричных символов.
    /// Именованные тома, заданные пользователем, так не выглядят и уже есть в
    /// локальной записи контейнера.
    public static func isAnonymousVolumeName(_ name: String) -> Bool {
        guard name.count == 64 else { return false }
        let hex = Set("0123456789abcdef")
        return name.lowercased().allSatisfy { hex.contains($0) }
    }

    /// Все фактические тома из `Mounts` (включая bind-точки, если Docker их
    /// вернул) в виде, пригодном для отображения в деталях контейнера.
    public static func mounts(from infos: [DockerContainerInspect.MountInfo]) -> [ContainerMount] {
        var result: [ContainerMount] = []
        for info in infos {
            let destination = (info.destination ?? "").trimmingCharacters(in: .whitespaces)
            guard !destination.isEmpty else { continue }
            let name = (info.name ?? "").trimmingCharacters(in: .whitespaces)
            let source = (info.source ?? "").trimmingCharacters(in: .whitespaces)
            let volume = !name.isEmpty ? name : source
            guard !volume.isEmpty else { continue }
            let mount = ContainerMount(
                volumeName: volume,
                containerPath: destination,
                readOnly: isReadOnly(info)
            )
            if !result.contains(mount) { result.append(mount) }
        }
        return result
    }

    /// Только тома (`Type == volume`), у которых Docker сообщил имя тома:
    /// именованные и анонимные тома образа.
    public static func namedVolumeMounts(from infos: [DockerContainerInspect.MountInfo]) -> [ContainerMount] {
        let volumes = infos.filter { info in
            let type = (info.type ?? "volume").lowercased()
            return type == "volume" && !((info.name ?? "").isEmpty)
        }
        return mounts(from: volumes)
    }

    /// Дополнить тома нового контейнера скрытыми анонимными томами образа,
    /// которые были у старого контейнера, но не попали в форму редактирования.
    ///
    /// Тома, которые уже есть в новой форме (`existing`) или были в прежней
    /// локальной записи (`original`), не трогаем: если пользователь удалил том
    /// из формы, он не должен возвращаться. Также не перекрываем точку
    /// монтирования, для которой в новой форме уже задан другой том.
    public static func preservingUnlistedAnonymousVolumes(
        existing: [ContainerMount],
        original: [ContainerMount],
        inspected: [DockerContainerInspect.MountInfo]
    ) -> [ContainerMount] {
        let existingPaths = Set(existing.map { normalizedPath($0.containerPath) })
        let originalPaths = Set(original.map { normalizedPath($0.containerPath) })
        var result = existing
        for info in inspected {
            let type = (info.type ?? "volume").lowercased()
            guard type == "volume" else { continue }
            let name = (info.name ?? "").trimmingCharacters(in: .whitespaces)
            guard isAnonymousVolumeName(name) else { continue }
            let destination = (info.destination ?? "").trimmingCharacters(in: .whitespaces)
            guard !destination.isEmpty else { continue }
            let key = normalizedPath(destination)
            guard !existingPaths.contains(key), !originalPaths.contains(key) else { continue }
            let mount = ContainerMount(
                volumeName: name,
                containerPath: destination,
                readOnly: isReadOnly(info)
            )
            if !result.contains(mount) { result.append(mount) }
        }
        return result
    }

    /// Дополнить локальную запись контейнера фактическими томами из inspect
    /// (новый контейнер: Docker уже создал анонимные тома образа, например
    /// `/var/opt/memos`). Точки монтирования, уже заданные в приложении, не
    /// перекрываются.
    public static func fillingMissingVolumeMounts(
        existing: [ContainerMount],
        inspected: [DockerContainerInspect.MountInfo]
    ) -> [ContainerMount] {
        let existingPaths = Set(existing.map { normalizedPath($0.containerPath) })
        var result = existing
        for mount in namedVolumeMounts(from: inspected) {
            let key = normalizedPath(mount.containerPath)
            guard !existingPaths.contains(key), !result.contains(mount) else { continue }
            result.append(mount)
        }
        return result
    }

    private static func isReadOnly(_ info: DockerContainerInspect.MountInfo) -> Bool {
        if info.rw == false { return true }
        let flags = (info.mode ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return flags.contains("ro")
    }

    private static func normalizedPath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespaces)
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}
