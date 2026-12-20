import Foundation
import DockerAPIKit
import Ext4Kit

/// Ошибка чтения журналов контейнеров с `data.img` без запущенной ВМ.
public enum LocalLogError: Error, LocalizedError, CustomStringConvertible, Equatable {
    case invalidIdentifier(String)
    case unavailable(String)
    case io(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidIdentifier(let id): return "недопустимый идентификатор приложения «\(id)»"
        case .unavailable(let message): return message
        case .io(let message): return "журналы на диске iPhone: \(message)"
        }
    }
}

/// Журналы контейнеров прямо в `data.img` (`/var/lib/stead/containers/<id>/sessions`),
/// пока ВМ выключена. Формат совпадает с `guest/agent/logs.go`: метаданные
/// сеанса `<номер>.json`, текст `<номер>.log` и ротации `<номер>.log.N`.
/// Запись идёт только при выключенной ВМ, поэтому чужих изменений здесь нет.
public final class LocalLogStore: @unchecked Sendable {
    public static let stateRoot = "/var/lib/stead"
    public static let containersRoot = stateRoot + "/containers"
    /// Сколько байт максимум читаем с конца сеанса, чтобы не тащить весь
    /// многомегабайтный журнал ради хвоста.
    public static let maxTailBytes = 4 << 20

    private let disk: URL

    public init(disk: URL) {
        self.disk = disk
    }

    /// Список сеансов контейнера с размерами и числом сегментов. Сеансы
    /// контейнера, остановленного вместе с ВМ, всегда `running: false`.
    public func sessions(containerID: String) throws -> DockerLogSessionsResponse {
        let cleanID = try Self.validated(containerID)
        let volume = try open()
        defer { try? volume.unmount() }
        guard let resolved = resolveContainerDir(volume: volume, containerID: cleanID) else {
            return DockerLogSessionsResponse(containerId: cleanID)
        }
        let dir = Self.containersRoot + "/" + resolved + "/sessions"
        guard let stat = try? volume.stat(dir), stat.isDirectory, !stat.isSymlink else {
            return DockerLogSessionsResponse(containerId: resolved)
        }
        let entries = (try? volume.listDirectory(dir)) ?? []
        var sessions: [DockerLogSession] = []
        for entry in entries {
            guard !entry.isDirectory, entry.name.hasSuffix(".json") else { continue }
            let rawID = String(entry.name.dropLast(5))
            guard let fileID = Int(rawID), fileID > 0 else { continue }
            let path = dir + "/" + entry.name
            guard let metaStat = try? volume.stat(path), metaStat.isRegular,
                  let data = try? volume.readFile(path),
                  let meta = try? JSONDecoder().decode(SessionMeta.self, from: data) else {
                continue
            }
            let segments = segmentNames(volume: volume, dir: dir, id: meta.id ?? fileID)
            var bytes: Int64 = 0
            for name in segments {
                if let st = try? volume.stat(dir + "/" + name), st.isRegular {
                    bytes += Int64(st.size)
                }
            }
            sessions.append(DockerLogSession(
                id: meta.id ?? fileID,
                startedAt: meta.startedAt ?? "",
                endedAt: meta.endedAt,
                durationMs: meta.durationMs ?? 0,
                exitCode: meta.exitCode,
                interrupted: meta.interrupted ?? false,
                running: false,
                logBytes: bytes,
                segments: segments.count
            ))
        }
        sessions.sort { $0.id < $1.id }
        let total = sessions.reduce(Int64(0)) { $0 + $1.logBytes }
        return DockerLogSessionsResponse(
            containerId: resolved,
            running: false,
            totalBytes: total,
            sessions: sessions
        )
    }

    /// Удалить каталог контейнера (`/var/lib/stead/containers/<id>`) вместе
    /// с его журналами и метаданными на `data.img`. Возвращает `true`, если
    /// каталог был и удалён.
    @discardableResult
    public func removeContainerState(containerID: String) throws -> Bool {
        let cleanID = try Self.validated(containerID)
        let volume = try open()
        defer { try? volume.unmount() }
        guard let resolved = resolveContainerDir(volume: volume, containerID: cleanID) else {
            return false
        }
        let dir = Self.containersRoot + "/" + resolved
        guard let stat = try? volume.stat(dir), stat.isDirectory, !stat.isSymlink else {
            return false
        }
        do {
            try LocalVolumeStore.removeRecursive(volume: volume, path: dir)
        } catch {
            throw LocalLogError.io("\(error)")
        }
        return true
    }

    /// Текст сеанса (или последнего сеанса, если `sessionID == nil`),
    /// последние `tail` строк. Сегменты читаются от свежего к старым, пока не
    /// наберется хвост или лимит байт.
    public func logText(containerID: String, sessionID: Int? = nil, tail: Int = 400) throws -> String {
        let cleanID = try Self.validated(containerID)
        let volume = try open()
        defer { try? volume.unmount() }
        guard let resolved = resolveContainerDir(volume: volume, containerID: cleanID) else {
            return ""
        }
        let dir = Self.containersRoot + "/" + resolved + "/sessions"
        let id: Int
        if let sessionID, sessionID > 0 {
            id = sessionID
        } else {
            let entries = (try? volume.listDirectory(dir)) ?? []
            let latest = entries.compactMap { entry -> Int? in
                guard !entry.isDirectory, entry.name.hasSuffix(".json") else { return nil }
                return Int(entry.name.dropLast(5))
            }.max()
            guard let latest else { return "" }
            id = latest
        }
        let newestFirst = segmentNames(volume: volume, dir: dir, id: id)
            .sorted { segmentIndex($0, id: id) < segmentIndex($1, id: id) }
        let limit = max(1, tail)
        var partsNewestFirst: [String] = []
        var newlines = 0
        var bytesRead = 0
        for name in newestFirst {
            let path = dir + "/" + name
            guard let st = try? volume.stat(path), st.isRegular else { continue }
            guard let data = try? volume.readFile(path) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            partsNewestFirst.append(text)
            newlines += text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
            bytesRead += data.count
            if newlines >= limit || bytesRead >= Self.maxTailBytes {
                break
            }
        }
        guard !partsNewestFirst.isEmpty else { return "" }
        let combined = partsNewestFirst.reversed().joined()
        return Self.tailLines(combined, limit: limit)
    }

    /// Последние `limit` строк текста; перевод строки в конце сохраняется и
    /// не считается отдельной пустой строкой.
    public static func tailLines(_ text: String, limit: Int) -> String {
        guard limit > 0, !text.isEmpty else { return text }
        let hasTrailingNewline = text.hasSuffix("\n")
        let body = hasTrailingNewline ? String(text.dropLast()) : text
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > limit else { return text }
        let result = lines.suffix(limit).joined(separator: "\n")
        return hasTrailingNewline ? result + "\n" : result
    }

    // MARK: - Сегменты и пути

    private struct SessionMeta: Decodable {
        var id: Int?
        var startedAt: String?
        var endedAt: String?
        var durationMs: Int64?
        var exitCode: Int?
        var interrupted: Bool?
    }

    private func open() throws -> Ext4Volume {
        guard FileManager.default.fileExists(atPath: disk.path) else {
            throw LocalLogError.unavailable("диск данных ещё не создан")
        }
        do {
            return try Ext4Volume(path: disk.path)
        } catch {
            throw LocalLogError.io("\(error)")
        }
    }

    private static func validated(_ id: String) throws -> String {
        let clean = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 128, clean != ".", clean != "..",
              !clean.contains("/"), !clean.contains("\\") else {
            throw LocalLogError.invalidIdentifier(id)
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard clean.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw LocalLogError.invalidIdentifier(id)
        }
        return clean
    }

    /// Каталог контейнера называется полным Docker-id; строка UI может нести
    /// короткий id, поэтому ищем точное имя или уникальный префикс.
    private func resolveContainerDir(volume: Ext4Volume, containerID: String) -> String? {
        guard volume.exists(Self.containersRoot), volume.isDirectory(Self.containersRoot) else {
            return nil
        }
        let exact = Self.containersRoot + "/" + containerID
        if let stat = try? volume.stat(exact), stat.isDirectory, !stat.isSymlink {
            return containerID
        }
        let entries = (try? volume.listDirectory(Self.containersRoot)) ?? []
        for entry in entries where entry.isDirectory && !entry.name.hasPrefix(".") {
            if entry.name.hasPrefix(containerID) || containerID.hasPrefix(entry.name) {
                return entry.name
            }
        }
        return nil
    }

    /// Имена сегментов сеанса: `<id>.log` и `<id>.log.N` (N > 0).
    private func segmentNames(volume: Ext4Volume, dir: String, id: Int) -> [String] {
        let base = "\(id).log"
        let entries = (try? volume.listDirectory(dir)) ?? []
        var names: [String] = []
        for entry in entries where !entry.isDirectory {
            let name = entry.name
            if name == base {
                names.append(name)
                continue
            }
            if name.hasPrefix(base + "."),
               let suffix = Int(name.dropFirst(base.count + 1)), suffix > 0 {
                names.append(name)
            }
        }
        return names
    }

    /// 0 у текущего `<id>.log`, N у резервной копии `<id>.log.N`.
    private func segmentIndex(_ name: String, id: Int) -> Int {
        let base = "\(id).log"
        if name == base { return 0 }
        return Int(name.dropFirst(base.count + 1)) ?? Int.max
    }
}
