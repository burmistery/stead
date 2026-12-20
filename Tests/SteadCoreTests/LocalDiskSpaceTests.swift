import XCTest
import Ext4Kit
@testable import SteadCore

final class LocalDiskSpaceTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-disk-\\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func makeImage() throws -> URL {
        let url = dir.appendingPathComponent("data.img")
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 32 << 20)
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
            throw XCTSkip("mke2fs недоступен: \\(message)")
        }
        return url
    }

    func testDiskSpaceReportsCapacityUsedAndFree() throws {
        let image = try makeImage()
        let before = try LocalDiskSpace.read(image: image)
        XCTAssertEqual(before.capacityBytes, 32 << 20)
        XCTAssertEqual(before.usedBytes + before.freeBytes, before.capacityBytes)
        XCTAssertGreaterThan(before.freeBytes, before.usedBytes)

        let volume = try Ext4Volume(path: image.path)
        try volume.ensureDirectory("/volume")
        try volume.writeFile("/volume/data.bin", data: Data(repeating: 0xAB, count: 2 << 20))
        try volume.unmount()

        let after = try LocalDiskSpace.read(image: image)
        XCTAssertEqual(after.capacityBytes, before.capacityBytes)
        XCTAssertGreaterThan(after.usedBytes, before.usedBytes)
        XCTAssertEqual(after.usedBytes + after.freeBytes, after.capacityBytes)
        XCTAssertGreaterThan(after.fractionUsed, 0)
    }
}
