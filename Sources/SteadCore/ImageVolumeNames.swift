import Foundation
import CodecKit

/// Имена автоматических томов образов (`VOLUME` в Dockerfile).
///
/// Каждый автоматический том называется `<образ>-XXXXXXXX`, где `<образ>` —
/// базовое имя образа (`neosmemo/memos:stable` → `memos`), а `XXXXXXXX` —
/// первые 8 символов lowercase hex SHA-256 от канонического имени образа и
/// пути монтирования. Правило совпадает с `guest/agent/imagevolumes.go`:
/// одинаковый образ и путь всегда дают одно имя (данные переиспользуются при
/// пересоздании контейнера), разные образы или пути — разные имена.
///
/// Здесь же — распознавание прежних имён (`filebrowser`,
/// `filebrowser-<8hex>`, `image-<8hex>`) и перевод локальных записей
/// контейнеров на новый формат, чтобы данные не потерялись.
public enum ImageVolumeNames {
    /// Каноническое имя образа — копия `normalizeImageRef` из гостевого агента:
    /// реестр, репозиторий и тег приводятся к `registry/repo:tag` (или
    /// `registry/repo@digest`), `docker.io` и `library/` подставляются.
    public static func canonicalImageReference(_ raw: String) -> String {
        let rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return "" }
        var digest = ""
        var namePart = rest
        if let at = rest.firstIndex(of: "@") {
            digest = String(rest[rest.index(after: at)...]).lowercased()
            namePart = String(rest[..<at])
        }
        var registry = "docker.io"
        var repo = namePart
        if let slash = namePart.firstIndex(of: "/") {
            let first = String(namePart[..<slash])
            if first.contains(where: { $0 == "." || $0 == ":" }) || first == "localhost" {
                registry = first.lowercased()
                switch registry {
                case "index.docker.io", "registry-1.docker.io", "registry.hub.docker.com":
                    registry = "docker.io"
                default:
                    break
                }
                repo = String(namePart[namePart.index(after: slash)...])
            }
        }
        var tag = "latest"
        let slash = repo.lastIndex(of: "/")
        if let colon = repo.lastIndex(of: ":"),
           slash == nil || colon > slash! {
            tag = String(repo[repo.index(after: colon)...])
            repo = String(repo[..<colon])
            if tag.isEmpty { tag = "latest" }
        }
        repo = repo.lowercased()
        if repo.isEmpty { return rest }
        if registry == "docker.io" && !repo.contains("/") {
            repo = "library/" + repo
        }
        if !digest.isEmpty {
            return registry + "/" + repo + "@" + digest
        }
        return registry + "/" + repo + ":" + tag
    }

    /// Нормализованный путь монтирования (как `filepath.Clean` для абсолютного
    /// пути: без хвостового слэша, кроме корня).
    public static func cleanTarget(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return "/" }
        let parts = path.split(separator: "/").filter { $0 != "." }
        if parts.isEmpty { return "/" }
        path = "/" + parts.joined(separator: "/")
        return path
    }

    /// Имя автоматического тома `<образ>-XXXXXXXX` для образа и пути.
    public static func autoName(imageReference: String, target: String) -> String {
        var canonical = canonicalImageReference(imageReference)
        if canonical.isEmpty {
            canonical = imageReference.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let key = canonical + "\u{0}" + cleanTarget(target)
        let hex = SHA256.hex(Data(key.utf8))
        let base = autoNameBase(imageReference)
        return base + "-" + String(hex.prefix(8))
    }

    /// Базовое имя образа для автотома, обрезанное так, чтобы вместе с
    /// `-XXXXXXXX` имя не превышало 64 символов.
    public static func autoNameBase(_ imageReference: String) -> String {
        var base = legacyBaseName(imageReference: imageReference)
        if base.utf8.count > 55 {
            base = String(base.prefix(55))
            base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
            if base.isEmpty { base = "volume" }
        }
        return base
    }

    /// Прежнее базовое имя тома по образу (`neosmemo/memos:stable` → `memos`).
    public static func legacyBaseName(imageReference: String) -> String {
        var ref = imageReference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = ref.firstIndex(of: "@") { ref = String(ref[..<at]) }
        if let slash = ref.lastIndex(of: "/") { ref = String(ref[ref.index(after: slash)...]) }
        if let colon = ref.firstIndex(of: ":") { ref = String(ref[..<colon]) }
        var name = ""
        for scalar in ref.lowercased().unicodeScalars {
            let v = scalar.value
            if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45 || v == 95 || v == 46 {
                name.unicodeScalars.append(scalar)
            } else {
                name.append("-")
            }
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
        if name.isEmpty { name = "volume" }
        if name.utf8.count > 64 {
            let sum = SHA256.hex(Data(name.utf8))
            name = String(name.prefix(55)) + "-" + String(sum.prefix(8))
        }
        return name
    }

    /// Имена, под которыми прежние версии могли создать автоматический том
    /// для данного образа и пути: `<образ>-<8hex пути>`, `<образ>` и
    /// `image-<8hex образа+пути>`.
    public static func legacyCandidates(imageReference: String, target: String) -> [String] {
        let base = legacyBaseName(imageReference: imageReference)
        let sum = SHA256.hex(Data(cleanTarget(target).utf8))
        let hashed = base + "-" + String(sum.prefix(8))
        var canonical = canonicalImageReference(imageReference)
        if canonical.isEmpty {
            canonical = imageReference.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let key = canonical + "\u{0}" + cleanTarget(target)
        let literal = "image-" + String(SHA256.hex(Data(key.utf8)).prefix(8))
        var out: [String] = []
        for name in [hashed, base, literal] where !out.contains(name) {
            out.append(name)
        }
        return out
    }

    /// Является ли имя прежним автоматическим именем для этого образа и пути.
    public static func isLegacyAutoName(_ name: String, imageReference: String, target: String) -> Bool {
        legacyCandidates(imageReference: imageReference, target: target).contains(name)
    }

    /// Перевести тома локальной записи контейнера со старых автоматических имён
    /// на `<образ>-XXXXXXXX`. Явные пользовательские тома (`stead-vol-…`) и любые
    /// другие имена не трогаются. Возвращает обновлённый список и пары
    /// `старое → новое` для переноса каталогов томов.
    public static func migratedMounts(
        _ mounts: [ContainerMount],
        imageReference: String
    ) -> (mounts: [ContainerMount], renames: [(from: String, to: String)]) {
        var result = mounts
        var renames: [(from: String, to: String)] = []
        for index in result.indices {
            let mount = result[index]
            guard !mount.volumeName.isEmpty else { continue }
            let newName = autoName(imageReference: imageReference, target: mount.containerPath)
            guard newName != mount.volumeName else { continue }
            guard isLegacyAutoName(mount.volumeName, imageReference: imageReference, target: mount.containerPath) else {
                continue
            }
            let pair = (from: mount.volumeName, to: newName)
            if !renames.contains(where: { $0.from == pair.from && $0.to == pair.to }) {
                renames.append(pair)
            }
            result[index].volumeName = newName
        }
        return (result, renames)
    }
}
