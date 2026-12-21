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
        case .io(let message): return "журналы на диске устройства: \(message)"
        }
    }
}

/// Журналы контейнеров прямо в `data.img` (`/containers/<id>/sessions` —
/// корень диска, который гость монтирует в `/var/lib/stead`), пока ВМ выключена. Формат совпадает с `guest/agent/logs.go`: метаданные
/// сеанса `<номер>.json`, текст `<номер>.log` и ротации `<номер>.log.N`.
/// Запись идёт только при выключенной ВМ, поэтому чужих изменений здесь нет.
public final class LocalLogStore: @unchecked Sendable {
    public static let stateRoot = "/var/lib/stead"
    /// На `data.img` каталог состояния лежит в корне: гость видит его как
    /// `/var/lib/stead/containers`, а сам диск — как `/containers`.
    public static let containersRoot = "/containers"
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

    /// Удалить каталог контейнера (`/containers/<id>`) вместе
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

    // MARK: - Настройки и очистка журналов без ВМ

    public static let settingsPath = "/log-settings.json"

    private struct SettingsFile: Codable {
        var retentionDays: Int
        var maxTotalBytes: Int64
    }

    private struct Candidate {
        var containerDir: String
        var sessionID: Int
        var endedAt: Date?
        var bytes: Int64
        var files: [String]
    }

    private static func defaultSettings() -> SettingsFile {
        SettingsFile(
            retentionDays: SteadConfig.Logs.retentionDays,
            maxTotalBytes: Int64(SteadConfig.Logs.maxTotalMB) * 1024 * 1024
        )
    }

    private func loadSettings(volume: Ext4Volume) -> SettingsFile {
        let defaults = Self.defaultSettings()
        guard let data = try? volume.readFile(Self.settingsPath),
              let decoded = try? JSONDecoder().decode(SettingsFile.self, from: data),
              decoded.retentionDays >= 0, decoded.retentionDays <= 3650,
              decoded.maxTotalBytes >= 0, decoded.maxTotalBytes <= 1 << 40 else {
            return defaults
        }
        return decoded
    }

    private func saveSettings(volume: Ext4Volume, settings: SettingsFile) throws {
        guard settings.retentionDays >= 0, settings.retentionDays <= 3650 else {
            throw LocalLogError.io("retentionDays должно быть от 0 до 3650")
        }
        guard settings.maxTotalBytes >= 0, settings.maxTotalBytes <= 1 << 40 else {
            throw LocalLogError.io("maxTotalBytes должно быть от 0 до 1 ТБ")
        }
        let data = try JSONEncoder().encode(settings) + Data("\n".utf8)
        try volume.writeFile(Self.settingsPath, data: data)
    }

    /// Занятый журналами объём и настройки хранения, прочитанные с `data.img`.
    public func storage() throws -> DockerLogStorage {
        let volume = try open()
        defer { try? volume.unmount() }
        let settings = loadSettings(volume: volume)
        let report = try report(volume: volume, settings: settings)
        return DockerLogStorage(
            totalBytes: report.totalBytes,
            sessionCount: report.sessionCount,
            containerCount: report.containerCount,
            retentionDays: settings.retentionDays,
            maxTotalBytes: settings.maxTotalBytes
        )
    }

    /// Изменить настройки хранения и сразу применить очистку без запуска ВМ.
    public func updateSettings(retentionDays: Int, maxTotalBytes: Int64) throws -> DockerLogStorage {
        guard retentionDays >= 0, retentionDays <= 3650 else {
            throw LocalLogError.io("retentionDays должно быть от 0 до 3650")
        }
        guard maxTotalBytes >= 0, maxTotalBytes <= 1 << 40 else {
            throw LocalLogError.io("maxTotalBytes должно быть от 0 до 1 ТБ")
        }
        let volume = try open()
        defer { try? volume.unmount() }
        let settings = SettingsFile(retentionDays: retentionDays, maxTotalBytes: maxTotalBytes)
        try saveSettings(volume: volume, settings: settings)
        return try prune(volume: volume, settings: settings)
    }

    /// Очистить журналы по сохранённым настройкам без запуска ВМ.
    public func prune() throws -> DockerLogStorage {
        let volume = try open()
        defer { try? volume.unmount() }
        let settings = loadSettings(volume: volume)
        return try prune(volume: volume, settings: settings)
    }

    /// Полностью очистить журналы всех контейнеров без запуска ВМ: удаляет
    /// файлы сеансов (`.json`, `.log*`) в `/sessions`, не трогая каталоги
    /// контейнеров, их файлы и настройки хранения.
    public func clearAll() throws -> DockerLogStorage {
        let volume = try open()
        defer { try? volume.unmount() }
        let settings = loadSettings(volume: volume)
        var freed: Int64 = 0
        var deleted = 0
        for dir in containerDirectories(volume: volume) {
            let sessionsDir = dir + "/sessions"
            guard let entries = try? volume.listDirectory(sessionsDir) else { continue }
            for entry in entries where !entry.isDirectory {
                let name = entry.name
                let isSession = name.hasSuffix(".json")
                let isLog = name.contains(".log")
                guard isSession || isLog else { continue }
                let path = sessionsDir + "/" + name
                let size: Int64
                if let stat = try? volume.stat(path), stat.isRegular {
                    size = Int64(stat.size)
                } else {
                    size = 0
                }
                do {
                    try volume.remove(path)
                } catch {
                    continue
                }
                freed += size
                if isSession { deleted += 1 }
            }
        }
        let finalReport = try report(volume: volume, settings: settings)
        return DockerLogStorage(
            totalBytes: finalReport.totalBytes,
            sessionCount: finalReport.sessionCount,
            containerCount: finalReport.containerCount,
            retentionDays: settings.retentionDays,
            maxTotalBytes: settings.maxTotalBytes,
            deletedSessions: deleted,
            freedBytes: freed
        )
    }

    private struct LogReport {
        var totalBytes: Int64 = 0
        var sessionCount: Int = 0
        var containerCount: Int = 0
    }

    private func containerDirectories(volume: Ext4Volume) -> [String] {
        guard volume.exists(Self.containersRoot), volume.isDirectory(Self.containersRoot) else {
            return []
        }
        return ((try? volume.listDirectory(Self.containersRoot)) ?? [])
            .filter { $0.isDirectory && !$0.name.hasPrefix(".") }
            .map { Self.containersRoot + "/" + $0.name }
    }

    private func report(volume: Ext4Volume, settings: SettingsFile) throws -> LogReport {
        var result = LogReport()
        for dir in containerDirectories(volume: volume) {
            let sessionsDir = dir + "/sessions"
            var hasLogs = false
            if let entries = try? volume.listDirectory(sessionsDir) {
                for entry in entries where !entry.isDirectory {
                    let path = sessionsDir + "/" + entry.name
                    if entry.name.hasSuffix(".json") {
                        result.sessionCount += 1
                    } else if entry.name.contains(".log") {
                        if let stat = try? volume.stat(path), stat.isRegular {
                            result.totalBytes += Int64(stat.size)
                            hasLogs = true
                        }
                    }
                }
            }
            if let stat = try? volume.stat(dir + "/log"), stat.isRegular {
                result.totalBytes += Int64(stat.size)
                hasLogs = true
            }
            if hasLogs { result.containerCount += 1 }
        }
        return result
    }

    private func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw)
    }

    private func prune(volume: Ext4Volume, settings: SettingsFile) throws -> DockerLogStorage {
        var candidates: [Candidate] = []
        var total: Int64 = 0
        for dir in containerDirectories(volume: volume) {
            let sessionsDir = dir + "/sessions"
            guard let entries = try? volume.listDirectory(sessionsDir) else { continue }
            for entry in entries where !entry.isDirectory && entry.name.hasSuffix(".json") {
                let jsonPath = sessionsDir + "/" + entry.name
                let rawID = String(entry.name.dropLast(5))
                guard let fileID = Int(rawID), fileID > 0,
                      let data = try? volume.readFile(jsonPath),
                      let meta = try? JSONDecoder().decode(SessionMeta.self, from: data) else {
                    continue
                }
                let id = meta.id ?? fileID
                var files = [jsonPath]
                var bytes: Int64 = 0
                for name in segmentNames(volume: volume, dir: sessionsDir, id: id) {
                    let path = sessionsDir + "/" + name
                    if let stat = try? volume.stat(path), stat.isRegular {
                        bytes += Int64(stat.size)
                        files.append(path)
                    }
                }
                total += bytes
                candidates.append(Candidate(
                    containerDir: dir,
                    sessionID: id,
                    endedAt: parseDate(meta.endedAt) ?? parseDate(meta.startedAt),
                    bytes: bytes,
                    files: files
                ))
            }
            if let stat = try? volume.stat(dir + "/log"), stat.isRegular {
                total += Int64(stat.size)
            }
        }

        var freed: Int64 = 0
        var deleted = 0
        func remove(_ candidate: Candidate) {
            for path in candidate.files {
                try? volume.remove(path)
            }
            freed += candidate.bytes
            total -= candidate.bytes
            deleted += 1
        }

        var remaining = candidates
        if settings.retentionDays > 0 {
            let cutoff = Date().addingTimeInterval(-Double(settings.retentionDays) * 24 * 3600)
            var kept: [Candidate] = []
            for candidate in remaining {
                if let endedAt = candidate.endedAt, endedAt < cutoff {
                    remove(candidate)
                } else {
                    kept.append(candidate)
                }
            }
            remaining = kept
        }
        if settings.maxTotalBytes > 0 && total > settings.maxTotalBytes {
            remaining.sort { ($0.endedAt ?? .distantPast) < ($1.endedAt ?? .distantPast) }
            for candidate in remaining {
                if total <= settings.maxTotalBytes { break }
                remove(candidate)
            }
        }

        let finalReport = try report(volume: volume, settings: settings)
        return DockerLogStorage(
            totalBytes: finalReport.totalBytes,
            sessionCount: finalReport.sessionCount,
            containerCount: finalReport.containerCount,
            retentionDays: settings.retentionDays,
            maxTotalBytes: settings.maxTotalBytes,
            deletedSessions: deleted,
            freedBytes: freed
        )
    }
}
