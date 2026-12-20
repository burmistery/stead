import XCTest
import Ext4Kit
@testable import SteadCore

/// Старые журналы контейнеров с `data.img` без запущенной ВМ.
final class LocalLogStoreTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-logs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func makeDataImage() throws -> URL {
        let url = dir.appendingPathComponent("data.img")
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(32) << 20)
        try handle.close()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "mke2fs", "-q", "-t", "ext4", "-O", "^metadata_csum",
            "-E", "lazy_itable_init=0,lazy_journal_init=0", "-F", url.path
        ]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw XCTSkip("mke2fs недоступен: \(message)")
        }
        return url
    }

    private func write(_ disk: URL, _ path: String, _ text: String) throws {
        let volume = try Ext4Volume(path: disk.path)
        defer { try? volume.unmount() }
        let parent = (path as NSString).deletingLastPathComponent
        try volume.ensureDirectory(parent)
        try volume.writeFile(path, data: Data(text.utf8))
    }

    func testSessionsAndTailFromRotatedSegments() throws {
        let disk = try makeDataImage()
        let fullID = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let sessionsDir = "/var/lib/stead/containers/\(fullID)/sessions"
        try write(disk, sessionsDir + "/1.json", """
        {"id":1,"startedAt":"2026-12-19T21:00:00Z","endedAt":"2026-12-19T21:00:02Z",
         "durationMs":2000,"exitCode":0,"interrupted":false}
        """)
        try write(disk, sessionsDir + "/1.log.2", "one\n")
        try write(disk, sessionsDir + "/1.log.1", "two\n")
        try write(disk, sessionsDir + "/1.log", "three\n")
        try write(disk, sessionsDir + "/2.json", """
        {"id":2,"startedAt":"2026-12-19T21:05:00Z","endedAt":"2026-12-19T21:05:01Z",
         "durationMs":1000,"exitCode":-1,"interrupted":true}
        """)
        try write(disk, sessionsDir + "/2.log", "newest\n")
        // Чужой каталог не должен смешиваться с этим контейнером.
        try write(disk, "/var/lib/stead/containers/other/sessions/9.json", #"{"id":9,"startedAt":"2026-12-19T20:00:00Z"}"#)

        let store = LocalLogStore(disk: disk)
        // Строка UI может нести короткий id — ищем по префиксу.
        let response = try store.sessions(containerID: String(fullID.prefix(12)))
        XCTAssertEqual(response.containerId, fullID)
        XCTAssertFalse(response.running)
        XCTAssertEqual(response.sessions.map(\.id), [1, 2])
        let first = response.sessions[0]
        XCTAssertEqual(first.startedAt, "2026-12-19T21:00:00Z")
        XCTAssertEqual(first.endedAt, "2026-12-19T21:00:02Z")
        XCTAssertEqual(first.durationMs, 2000)
        XCTAssertEqual(first.exitCode, 0)
        XCTAssertFalse(first.interrupted)
        XCTAssertFalse(first.running)
        XCTAssertEqual(first.segments, 3)
        XCTAssertEqual(first.logBytes, Int64("one\ntwo\nthree\n".utf8.count))
        let second = response.sessions[1]
        XCTAssertTrue(second.interrupted)
        XCTAssertEqual(second.exitCode, -1)
        XCTAssertEqual(second.segments, 1)
        XCTAssertEqual(response.totalBytes, first.logBytes + second.logBytes)

        XCTAssertEqual(try store.logText(containerID: fullID, sessionID: 1, tail: 2), "two\nthree\n")
        XCTAssertEqual(try store.logText(containerID: fullID, sessionID: 1, tail: 400), "one\ntwo\nthree\n")
        XCTAssertEqual(try store.logText(containerID: fullID, tail: 1), "newest\n")
        XCTAssertEqual(LocalLogStore.tailLines("a\nb\nc\n", limit: 2), "b\nc\n")
        XCTAssertEqual(LocalLogStore.tailLines("a\nb", limit: 2), "a\nb")
    }

    func testMissingContainerIsEmptyAndBadIDRejected() throws {
        let disk = try makeDataImage()
        let store = LocalLogStore(disk: disk)
        let empty = try store.sessions(containerID: "deadbeef")
        XCTAssertTrue(empty.sessions.isEmpty)
        XCTAssertEqual(empty.totalBytes, 0)
        XCTAssertEqual(try store.logText(containerID: "deadbeef"), "")
        XCTAssertThrowsError(try store.sessions(containerID: "../etc"))
        XCTAssertThrowsError(try store.logText(containerID: "a/b"))
        let missingStore = LocalLogStore(disk: dir.appendingPathComponent("nope.img"))
        XCTAssertThrowsError(try missingStore.sessions(containerID: "deadbeef"))
    }

    func testRemoveContainerStateRemovesDirectoryAndKeepsOthers() throws {
        let disk = try makeDataImage()
        let fullID = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let otherID = "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"
        let sessionsDir = "/var/lib/stead/containers/\(fullID)/sessions"
        try write(disk, sessionsDir + "/1.json", #"{"id":1,"startedAt":"2026-12-19T21:00:00Z"}"#)
        try write(disk, sessionsDir + "/1.log", "log\n")
        try write(disk, "/var/lib/stead/containers/\(fullID)/hosts", "127.0.0.1 localhost\n")
        try write(disk, "/var/lib/stead/containers/\(otherID)/sessions/1.log", "keep\n")
        try write(disk, "/var/lib/stead/containers/\(otherID)/sessions/1.json", #"{"id":1,"startedAt":"2026-12-19T21:00:00Z"}"#)

        let store = LocalLogStore(disk: disk)
        // Строка UI может нести короткий id — каталог ищется по префиксу.
        XCTAssertTrue(try store.removeContainerState(containerID: String(fullID.prefix(12))))
        XCTAssertFalse(try store.removeContainerState(containerID: fullID))

        do {
            let volume = try Ext4Volume(path: disk.path)
            defer { try? volume.unmount() }
            XCTAssertFalse(volume.exists("/var/lib/stead/containers/\(fullID)"))
            XCTAssertTrue(volume.exists("/var/lib/stead/containers/\(otherID)/sessions/1.log"))
        }
        XCTAssertTrue(try store.sessions(containerID: fullID).sessions.isEmpty)
        XCTAssertEqual(try store.logText(containerID: otherID), "keep\n")
    }

    func testOfflineStorageSettingsAndPrune() throws {
        let disk = try makeDataImage()
        let oldID = "1111111111111111111111111111111111111111111111111111111111111111"
        let newID = "2222222222222222222222222222222222222222222222222222222222222222"
        let oldDir = "/var/lib/stead/containers/\(oldID)/sessions"
        let newDir = "/var/lib/stead/containers/\(newID)/sessions"
        try write(disk, oldDir + "/1.json", #"{"id":1,"startedAt":"2020-01-01T00:00:00Z","endedAt":"2020-01-01T00:00:01Z"}"#)
        try write(disk, oldDir + "/1.log", String(repeating: "old\n", count: 100))
        let now = ISO8601DateFormatter().string(from: Date())
        try write(disk, newDir + "/2.json", #"{"id":2,"startedAt":"\#(now)"}"#)
        try write(disk, newDir + "/2.log", String(repeating: "new\n", count: 100))

        let store = LocalLogStore(disk: disk)
        let storage = try store.storage()
        XCTAssertEqual(storage.sessionCount, 2)
        XCTAssertEqual(storage.containerCount, 2)
        XCTAssertEqual(storage.retentionDays, SteadConfig.Logs.retentionDays)
        XCTAssertEqual(storage.maxTotalBytes, Int64(SteadConfig.Logs.maxTotalMB) * 1024 * 1024)
        XCTAssertEqual(storage.totalBytes, Int64("old\n".utf8.count * 100 + "new\n".utf8.count * 100))

        // Срок хранения 7 дней: старый сеанс удаляется, свежий остаётся.
        let pruned = try store.prune()
        XCTAssertEqual(pruned.deletedSessions, 1)
        XCTAssertEqual(pruned.sessionCount, 1)
        XCTAssertEqual(pruned.totalBytes, Int64("new\n".utf8.count * 100))
        XCTAssertFalse(try store.sessions(containerID: oldID).sessions.contains { $0.id == 1 })
        XCTAssertEqual(try store.sessions(containerID: newID).sessions.map(\.id), [2])

        // Новые настройки сохраняются в data.img и применяются сразу.
        let updated = try store.updateSettings(retentionDays: 30, maxTotalBytes: 1)
        XCTAssertEqual(updated.retentionDays, 30)
        XCTAssertEqual(updated.maxTotalBytes, 1)
        XCTAssertEqual(updated.sessionCount, 0)
        XCTAssertEqual(updated.deletedSessions, 1)
        XCTAssertGreaterThan(updated.freedBytes ?? 0, 0)
        XCTAssertEqual(try LocalLogStore(disk: disk).storage().retentionDays, 30)
        XCTAssertEqual(try LocalLogStore(disk: disk).storage().maxTotalBytes, 1)
    }

    func testClearAllRemovesSessionFilesKeepsContainerFilesAndSettings() throws {
        let disk = try makeDataImage()
        let firstID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let secondID = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let firstSessions = "/var/lib/stead/containers/\(firstID)/sessions"
        let secondSessions = "/var/lib/stead/containers/\(secondID)/sessions"
        let store = LocalLogStore(disk: disk)
        _ = try store.updateSettings(retentionDays: 14, maxTotalBytes: 4096)

        let firstJSON = #"{"id":1,"startedAt":"2026-12-19T21:00:00Z"}"# + "\n"
        let secondJSON = #"{"id":2,"startedAt":"2026-12-19T21:05:00Z"}"# + "\n"
        let firstLog = "first\n"
        let rotated = "rotated\n"
        let secondLog = "second\n"
        let thirdJSON = #"{"id":3,"startedAt":"2026-12-19T22:00:00Z"}"# + "\n"
        let thirdLog = "third\n"
        try write(disk, firstSessions + "/1.json", firstJSON)
        try write(disk, firstSessions + "/1.log", firstLog)
        try write(disk, firstSessions + "/1.log.1", rotated)
        try write(disk, firstSessions + "/2.json", secondJSON)
        try write(disk, firstSessions + "/2.log", secondLog)
        try write(disk, firstSessions + "/keep.txt", "keep\n")
        try write(disk, secondSessions + "/3.json", thirdJSON)
        try write(disk, secondSessions + "/3.log", thirdLog)
        try write(disk, "/var/lib/stead/containers/\(firstID)/hosts", "127.0.0.1 localhost\n")

        let report = try store.clearAll()
        let expectedFreed = [firstJSON, secondJSON, firstLog, rotated, secondLog, thirdJSON, thirdLog]
            .reduce(Int64(0)) { $0 + Int64($1.utf8.count) }
        XCTAssertEqual(report.deletedSessions, 3)
        XCTAssertEqual(report.freedBytes, expectedFreed)
        XCTAssertEqual(report.sessionCount, 0)
        XCTAssertEqual(report.containerCount, 0)
        XCTAssertEqual(report.totalBytes, 0)
        XCTAssertEqual(report.retentionDays, 14)
        XCTAssertEqual(report.maxTotalBytes, 4096)

        XCTAssertTrue(try store.sessions(containerID: firstID).sessions.isEmpty)
        XCTAssertTrue(try store.sessions(containerID: secondID).sessions.isEmpty)
        do {
            let volume = try Ext4Volume(path: disk.path)
            defer { try? volume.unmount() }
            XCTAssertFalse(volume.exists(firstSessions + "/1.json"))
            XCTAssertFalse(volume.exists(firstSessions + "/1.log"))
            XCTAssertFalse(volume.exists(firstSessions + "/1.log.1"))
            XCTAssertFalse(volume.exists(secondSessions + "/3.json"))
            XCTAssertFalse(volume.exists(secondSessions + "/3.log"))
            XCTAssertTrue(volume.exists(firstSessions + "/keep.txt"))
            XCTAssertTrue(volume.exists("/var/lib/stead/containers/\(firstID)/hosts"))
            XCTAssertTrue(volume.exists(LocalLogStore.settingsPath))
        }

        let again = try store.clearAll()
        XCTAssertEqual(again.deletedSessions, 0)
        XCTAssertEqual(again.freedBytes, 0)
        XCTAssertEqual(again.totalBytes, 0)
        XCTAssertEqual(again.retentionDays, 14)
        XCTAssertEqual(again.maxTotalBytes, 4096)
    }
}
