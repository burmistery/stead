import XCTest
import Ext4Kit
import DockerAPIKit
@testable import SteadCore

/// Тома на `data.img` силами iPhone, без гостя и Docker.
final class LocalVolumeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-volume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func makeDataImage(name: String = "data.img", megabytes: Int = 32) throws -> URL {
        let url = dir.appendingPathComponent(name)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(megabytes) << 20)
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

    func testVolumesCRUDAndRefCounts() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        XCTAssertEqual(try store.listVolumes(), [])

        let created = try store.createVolume(name: "site", labels: ["app": "web"])
        XCTAssertEqual(created.name, "site")
        XCTAssertEqual(created.labels, ["app": "web"])
        XCTAssertEqual(created.mountpoint, "/var/lib/stead/volumes/site")

        let listed = try store.listVolumes(refCounts: ["site": 2])
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].refCount, 2)
        XCTAssertEqual(listed[0].sizeBytes, 0)

        XCTAssertThrowsError(try store.removeVolume(name: "site", refCounts: ["site": 2])) { error in
            XCTAssertTrue((error as? LocalVolumeError)?.description.contains("используется") == true)
        }
        try store.removeVolume(name: "site", force: true, refCounts: ["site": 2])
        XCTAssertEqual(try store.listVolumes(), [])
    }

    func testVolumeRemoveForcedAndMetadata() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "data", labels: ["role": "db"])
        try store.removeVolume(name: "data", force: true, refCounts: ["data": 1])
        XCTAssertEqual(try store.listVolumes(), [])
        XCTAssertThrowsError(try store.removeVolume(name: "data")) { error in
            XCTAssertEqual(error as? LocalVolumeError, .notFound("том data не найден"))
        }
    }

    func testFilesReadWriteMkdirMoveDeleteAndPathSafety() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "web")

        try store.createDirectory(volume: "web", path: "/etc")
        let written = try store.writeFile(volume: "web", path: "/etc/index.html", data: Data("hi".utf8))
        XCTAssertEqual(written.path, "/etc/index.html")
        XCTAssertEqual(written.sizeBytes, 2)
        XCTAssertEqual(try store.readFile(volume: "web", path: "/etc/index.html"), Data("hi".utf8))

        let listing = try store.listFiles(volume: "web", path: "/")
        XCTAssertEqual(listing.entries.map(\.name), ["etc"])
        XCTAssertTrue(listing.entries[0].isDirectory)
        XCTAssertEqual(listing.sizeBytes, 2)

        let stat = try store.statFile(volume: "web", path: "/etc/index.html")
        XCTAssertFalse(stat.isDirectory)
        XCTAssertEqual(stat.sizeBytes, 2)

        try store.moveOrCopy(volume: "web", from: "/etc/index.html", to: "/index.txt", move: true, overwrite: false)
        XCTAssertEqual(try store.readFile(volume: "web", path: "/index.txt"), Data("hi".utf8))
        XCTAssertThrowsError(try store.readFile(volume: "web", path: "/etc/index.html"))

        try store.deletePath(volume: "web", path: "/etc", recursive: true)
        XCTAssertEqual(try store.listFiles(volume: "web", path: "/").entries.map(\.name), ["index.txt"])

        XCTAssertThrowsError(try store.readFile(volume: "web", path: "/../secret")) { error in
            XCTAssertEqual(
                error as? LocalVolumeError,
                .invalidPath("путь выходит за пределы тома")
            )
        }
        XCTAssertThrowsError(try store.writeFile(volume: "web", path: "/", data: Data())) { error in
            XCTAssertTrue((error as? LocalVolumeError)?.description.contains("корня") == true)
        }
    }

    func testSymlinkInsideVolumeIsRejected() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "web")
        do {
            let volume = try Ext4Volume(path: disk.path)
            try volume.createSymlink(target: "/etc", at: LocalVolumeStore.volumesRoot + "/web/link")
            try volume.unmount()
        }
        XCTAssertThrowsError(try store.listFiles(volume: "web", path: "/link")) { error in
            XCTAssertTrue((error as? LocalVolumeError)?.description.contains("символические") == true)
        }
        XCTAssertThrowsError(try store.readFile(volume: "web", path: "/link/passwd"))
    }

    func testOfflineStoreUsesGuestDiskLayoutInRoot() throws {
        let disk = try makeDataImage()
        // Раскладка гостя: data.img смонтирован в /var/lib/stead, значит на
        // самом диске том лежит в корне — /volumes/<имя>, /volume-meta/<имя>.json.
        do {
            let volume = try Ext4Volume(path: disk.path)
            try volume.ensureDirectory("/volumes/memos")
            try volume.writeFile("/volumes/memos/hello.txt", data: Data("guest".utf8))
            try volume.writeFile(
                "/volume-meta/memos.json",
                data: Data(#"{"createdAt":"2026-01-01T00:00:00Z","labels":{"stead.name":"Заметки"}}"#.utf8)
            )
            try volume.unmount()
        }
        let store = LocalVolumeStore(disk: disk)
        let listed = try store.listVolumes()
        XCTAssertEqual(listed.map(\.name), ["memos"])
        XCTAssertEqual(listed[0].mountpoint, "/var/lib/stead/volumes/memos")
        XCTAssertEqual(listed[0].labels["stead.name"], "Заметки")
        XCTAssertEqual(try store.readFile(volume: "memos", path: "/hello.txt"), Data("guest".utf8))

        // Созданный без ВМ том тоже должен попасть в гостевую раскладку.
        _ = try store.createVolume(name: "site")
        do {
            let volume = try Ext4Volume(path: disk.path)
            defer { try? volume.unmount() }
            XCTAssertTrue(volume.exists("/volumes/site"))
            XCTAssertTrue(volume.exists("/volume-meta/site.json"))
            XCTAssertFalse(volume.exists("/var/lib/stead"))
            XCTAssertThrowsError(try volume.readFile("/var/lib/stead"))
        }
    }

    func testDisplayNameLabelPersistsInLocalStoreAndFilesWork() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        let internalName = VolumeNames.newInternalName(existing: [])
        let labels = VolumeNames.labels(addingDisplayName: "Мои данные 🚀", to: ["tier": "db"])
        let created = try store.createVolume(name: internalName, labels: labels)
        XCTAssertEqual(created.name, internalName)
        XCTAssertEqual(created.labels["stead.name"], "Мои данные 🚀")
        XCTAssertEqual(created.labels["tier"], "db")

        // Повторное создание с пустыми метками не затирает сохранённую метку.
        _ = try store.createVolume(name: internalName, labels: [:])
        let listed = try store.listVolumes()
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].labels["stead.name"], "Мои данные 🚀")
        XCTAssertEqual(listed[0].labels["tier"], "db")

        try store.createDirectory(volume: internalName, path: "/docs")
        _ = try store.writeFile(volume: internalName, path: "/docs/readme.txt", data: Data("ok".utf8))
        XCTAssertEqual(
            try store.listFiles(volume: internalName, path: "/docs").entries.map(\.name),
            ["readme.txt"]
        )
        XCTAssertEqual(
            try store.readFile(volume: internalName, path: "/docs/readme.txt"),
            Data("ok".utf8)
        )
    }
    func testRenameVolumePreservesFilesAndLabels() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        let old = ImageVolumeNames.legacyBaseName(imageReference: "filebrowser/filebrowser")
        XCTAssertEqual(old, "filebrowser")
        _ = try store.createVolume(
            name: old,
            labels: VolumeNames.labels(addingDisplayName: "Файлы", to: ["tier": "data"])
        )
        _ = try store.writeFile(volume: old, path: "/db.sqlite", data: Data("files".utf8))

        let new = ImageVolumeNames.autoName(imageReference: "filebrowser/filebrowser", target: "/database")
        XCTAssertTrue(new.hasPrefix("filebrowser-"))
        XCTAssertEqual(new.count, "filebrowser-".count + 8)
        XCTAssertTrue(try store.renameVolume(from: old, to: new))
        // Повторный вызов идемпотентен.
        XCTAssertFalse(try store.renameVolume(from: old, to: new))

        let listed = try store.listVolumes()
        XCTAssertEqual(listed.map(\.name), [new])
        XCTAssertEqual(listed[0].labels["stead.name"], "Файлы")
        XCTAssertEqual(listed[0].labels["tier"], "data")
        XCTAssertEqual(try store.readFile(volume: new, path: "/db.sqlite"), Data("files".utf8))
    }

}
