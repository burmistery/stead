import XCTest
import Ext4Kit
import DockerAPIKit
@testable import SteadCore

/// Экспорт тома в `tar.gz` и импорт архива в новый том — на настоящем
/// ext4-образе (`data.img`), без гостя и Docker.
final class VolumeArchiveTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-varchive-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - Ручной tar для негативных случаев

    private func tarHeader(
        name: String,
        typeflag: UInt8,
        mode: Int,
        size: Int,
        linkname: String = ""
    ) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, _ offset: Int) {
            for (index, byte) in Array(text.utf8).enumerated() where offset + index < 512 {
                header[offset + index] = byte
            }
        }
        func octal(_ value: Int, width: Int) -> String {
            let digits = String(value, radix: 8)
            return String(repeating: "0", count: max(0, width - 1 - digits.count)) + digits
        }
        put(name, 0)
        put(octal(mode, width: 8), 100)
        put(octal(0, width: 8), 108)
        put(octal(0, width: 8), 116)
        put(octal(size, width: 12), 124)
        put(octal(1_700_000_000, width: 12), 136)
        for index in 148..<156 { header[index] = 32 }
        header[156] = typeflag
        put(linkname, 157)
        put("ustar", 257)
        header[263] = UInt8(ascii: "0")
        header[264] = UInt8(ascii: "0")
        var sum = 0
        for byte in header { sum += Int(byte) }
        put(octal(sum, width: 7), 148)
        header[155] = 32
        return header
    }

    private struct RawEntry {
        var name: String
        var typeflag: UInt8 = UInt8(ascii: "0")
        var mode: Int = 0o644
        var data: Data = Data()
        var linkname: String = ""
    }

    private func rawTar(_ entries: [RawEntry]) -> Data {
        var bytes: [UInt8] = []
        for entry in entries {
            bytes += tarHeader(
                name: entry.name,
                typeflag: entry.typeflag,
                mode: entry.mode,
                size: entry.data.count,
                linkname: entry.linkname
            )
            bytes += Array(entry.data)
            let padding = (512 - (entry.data.count % 512)) % 512
            if padding > 0 { bytes += [UInt8](repeating: 0, count: padding) }
        }
        bytes += [UInt8](repeating: 0, count: 1024)
        return Data(bytes)
    }

    private func writeArchive(_ data: Data, name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    // MARK: - Круговорот

    func testExportImportRoundTripKeepsFilesDirectoriesAndContent() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "site")
        let page = Data("<h1>Привет, Stead</h1>".utf8)
        try store.writeFile(volume: "site", path: "/index.html", data: page)
        try store.createDirectory(volume: "site", path: "/assets/img")
        try store.writeFile(volume: "site", path: "/assets/img/empty.txt", data: Data())
        var binary = Data()
        for index in 0..<300 { binary.append(UInt8(index % 256)) }
        binary.append(Data(repeating: 0, count: 4096))
        try store.writeFile(volume: "site", path: "/assets/img/logo.bin", data: binary)
        // Длинное имя (>100 байт): писатель обязан положить путь в PAX-заголовок.
        let longName = "длинное-имя-файла-" + String(repeating: "a", count: 90) + ".txt"
        let longPath = "/assets/" + longName
        try store.writeFile(volume: "site", path: longPath, data: Data("long".utf8))

        let archive = dir.appendingPathComponent("site-backup.tar.gz")
        try store.exportArchive(name: "site", to: archive)

        // Настоящий gzip-поток (магия 1f 8b), а не «просто tar».
        let head = Array(try Data(contentsOf: archive).prefix(2))
        XCTAssertEqual(head, [0x1F, 0x8B])

        let imported = try store.importArchive(from: archive)
        XCTAssertEqual(VolumeNames.displayName(inLabels: imported.labels), "site-backup")
        XCTAssertEqual(imported.mountpoint, "/var/lib/stead/volumes/\(imported.name)")
        XCTAssertTrue(imported.name.hasPrefix(VolumeNames.internalPrefix))

        let listing = try store.listFiles(volume: imported.name, path: "/")
        XCTAssertEqual(listing.entries.map(\.name).sorted(), ["assets", "index.html"])
        let assets = listing.entries.first { $0.name == "assets" }
        XCTAssertEqual(assets?.isDirectory, true)
        XCTAssertEqual(try store.readFile(volume: imported.name, path: "/index.html"), page)
        let imageDir = try store.listFiles(volume: imported.name, path: "/assets/img")
        XCTAssertEqual(imageDir.entries.map(\.name).sorted(), ["empty.txt", "logo.bin"])
        XCTAssertEqual(try store.readFile(volume: imported.name, path: "/assets/img/logo.bin"), binary)
        XCTAssertEqual(try store.readFile(volume: imported.name, path: "/assets/img/empty.txt"), Data())
        XCTAssertEqual(try store.readFile(volume: imported.name, path: longPath), Data("long".utf8))

        // Архив читает системный tar (GNU tar): формат совместим с десктопом.
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/tar") {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["-tzf", archive.path]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            try process.run()
            process.waitUntilExit()
            let listing = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, listing)
            XCTAssertTrue(listing.contains("index.html"), listing)
            XCTAssertTrue(listing.contains("assets/img/logo.bin"), listing)
            XCTAssertTrue(listing.contains(longName), listing)
        }
    }

    func testEmptyVolumeExportsValidEmptyArchive() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "src")
        let archive = dir.appendingPathComponent("empty.tar.gz")
        try store.exportArchive(name: "src", to: archive)
        let data = try Data(contentsOf: archive)
        XCTAssertGreaterThan(data.count, 0)
        XCTAssertEqual(Array(data.prefix(2)), [0x1F, 0x8B])

        let imported = try store.importArchive(from: archive)
        XCTAssertEqual(VolumeNames.displayName(inLabels: imported.labels), "empty")
        XCTAssertEqual(try store.listFiles(volume: imported.name, path: "/").entries, [])
    }

    func testImportCollisionAddsNumericSuffix() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "site")
        try store.writeFile(volume: "site", path: "/a.txt", data: Data("a".utf8))
        let archive = dir.appendingPathComponent("backup.tar.gz")
        try store.exportArchive(name: "site", to: archive)

        let first = try store.importArchive(from: archive)
        let second = try store.importArchive(from: archive)
        let third = try store.importArchive(from: archive, preferredName: "backup")
        XCTAssertEqual(VolumeNames.displayName(inLabels: first.labels), "backup")
        XCTAssertEqual(VolumeNames.displayName(inLabels: second.labels), "backup-2")
        XCTAssertEqual(VolumeNames.displayName(inLabels: third.labels), "backup-3")
        XCTAssertNotEqual(first.name, second.name)
        XCTAssertEqual(try store.listVolumes().count, 4)
        XCTAssertEqual(try store.readFile(volume: second.name, path: "/a.txt"), Data("a".utf8))
    }

    func testBrokenArchiveLeavesNoHalfVolume() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        let broken = try writeArchive(Data("это не tar и не gzip".utf8), name: "broken.tar")
        XCTAssertThrowsError(try store.importArchive(from: broken)) { error in
            guard case VolumeArchiveError.corrupted = error else {
                return XCTFail("ждали «архив повреждён», получили \(error)")
            }
        }
        XCTAssertEqual(try store.listVolumes(), [])

        // Обрезанный gzip: магия есть, потока нет.
        var truncated = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3])
        truncated.append(Data([0xAA, 0xBB, 0xCC]))
        let cut = try writeArchive(truncated, name: "cut.tar.gz")
        XCTAssertThrowsError(try store.importArchive(from: cut)) { error in
            guard case VolumeArchiveError.corrupted = error else {
                return XCTFail("ждали «архив повреждён», получили \(error)")
            }
        }
        XCTAssertEqual(try store.listVolumes(), [])
    }

    func testUnsafePathsInArchiveAreRejected() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)

        let parentEscape = try writeArchive(
            rawTar([RawEntry(name: "../escape.txt", data: Data("x".utf8))]),
            name: "escape.tar"
        )
        XCTAssertThrowsError(try store.importArchive(from: parentEscape)) { error in
            guard case VolumeArchiveError.unsafePath = error else {
                return XCTFail("ждали недопустимый путь, получили \(error)")
            }
        }
        XCTAssertEqual(try store.listVolumes(), [])

        let absolute = try writeArchive(
            rawTar([RawEntry(name: "/etc/passwd", data: Data("x".utf8))]),
            name: "absolute.tar"
        )
        XCTAssertThrowsError(try store.importArchive(from: absolute)) { error in
            guard case VolumeArchiveError.unsafePath = error else {
                return XCTFail("ждали недопустимый путь, получили \(error)")
            }
        }
        XCTAssertEqual(try store.listVolumes(), [])

        // Симлинк наружу тома — запрещён; внутрь (../index.html из dir/) — можно.
        let escapeLink = try writeArchive(
            rawTar([
                RawEntry(name: "dir/", typeflag: UInt8(ascii: "5"), mode: 0o755),
                RawEntry(
                    name: "dir/link",
                    typeflag: UInt8(ascii: "2"),
                    mode: 0o777,
                    linkname: "../../etc/passwd"
                ),
            ]),
            name: "escape-link.tar"
        )
        XCTAssertThrowsError(try store.importArchive(from: escapeLink)) { error in
            guard case VolumeArchiveError.unsafePath = error else {
                return XCTFail("ждали недопустимый путь, получили \(error)")
            }
        }
        XCTAssertEqual(try store.listVolumes(), [])

        let innerLink = try writeArchive(
            rawTar([
                RawEntry(name: "dir/", typeflag: UInt8(ascii: "5"), mode: 0o755),
                RawEntry(name: "index.html", data: Data("page".utf8)),
                RawEntry(
                    name: "dir/link",
                    typeflag: UInt8(ascii: "2"),
                    mode: 0o777,
                    linkname: "../index.html"
                ),
            ]),
            name: "inner-link.tar"
        )
        let imported = try store.importArchive(from: innerLink)
        let listing = try store.listFiles(volume: imported.name, path: "/dir")
        let link = listing.entries.first { $0.name == "link" }
        XCTAssertEqual(link?.symlink, "../index.html")
        XCTAssertEqual(try store.readFile(volume: imported.name, path: "/index.html"), Data("page".utf8))
    }

    func testArchiveDisplayNameFromFileName() {
        XCTAssertEqual(LocalVolumeStore.displayName(fromArchiveFile: "my backup.tar.gz"), "my backup")
        XCTAssertEqual(LocalVolumeStore.displayName(fromArchiveFile: "site.tgz"), "site")
        XCTAssertEqual(LocalVolumeStore.displayName(fromArchiveFile: "data.tar"), "data")
        XCTAssertEqual(LocalVolumeStore.displayName(fromArchiveFile: "data"), "data")
        XCTAssertEqual(LocalVolumeStore.displayName(fromArchiveFile: ".tar.gz"), "Том")
        XCTAssertEqual(LocalVolumeStore.displayName(fromArchiveFile: "a/b:c.tar.gz"), "a-b-c")
        let long = String(repeating: "я", count: 120) + ".tar.gz"
        XCTAssertEqual(LocalVolumeStore.displayName(fromArchiveFile: long).count, VolumeNames.maxDisplayLength)
        XCTAssertEqual(LocalVolumeStore.displayNameWithSuffix("backup", index: 2), "backup-2")
        let longSuffix = LocalVolumeStore.displayNameWithSuffix(
            String(repeating: "x", count: VolumeNames.maxDisplayLength),
            index: 12
        )
        XCTAssertEqual(longSuffix.count, VolumeNames.maxDisplayLength)
        XCTAssertTrue(longSuffix.hasSuffix("-12"))
    }

    func testImportWithExplicitDisplayName() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        let archive = try writeArchive(
            rawTar([RawEntry(name: "note.txt", data: Data("hello".utf8))]),
            name: "whatever.tar"
        )
        let imported = try store.importArchive(from: archive, preferredName: "Заметки")
        XCTAssertEqual(VolumeNames.displayName(inLabels: imported.labels), "Заметки")
        XCTAssertEqual(try store.readFile(volume: imported.name, path: "/note.txt"), Data("hello".utf8))
    }
}
