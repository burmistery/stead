import Foundation
import Ext4Kit

/// Занятое и свободное место файловой системы образа (`data.img`, `images.img`).
public struct DiskSpaceInfo: Equatable, Sendable {
    public let capacityBytes: Int64
    public let usedBytes: Int64
    public let freeBytes: Int64

    public init(capacityBytes: Int64, usedBytes: Int64, freeBytes: Int64) {
        self.capacityBytes = capacityBytes
        self.usedBytes = usedBytes
        self.freeBytes = freeBytes
    }

    public var fractionUsed: Double {
        guard capacityBytes > 0 else { return 0 }
        return Double(usedBytes) / Double(capacityBytes)
    }
}

/// Чтение статистики ext4 из образов без запуска ВМ.
public enum LocalDiskSpace {
    public static func read(image: URL) throws -> DiskSpaceInfo {
        guard FileManager.default.fileExists(atPath: image.path) else {
            throw LocalLogError.unavailable("образ \(image.lastPathComponent) ещё не создан")
        }
        do {
            let volume = try Ext4Volume(path: image.path)
            defer { try? volume.unmount() }
            let stats = try volume.stats()
            let blockSize = Int64(stats.blockSize)
            let capacity = Int64(stats.blocks) * blockSize
            let free = Int64(stats.freeBlocks) * blockSize
            let used = max(0, capacity - free)
            return DiskSpaceInfo(capacityBytes: capacity, usedBytes: used, freeBytes: free)
        } catch {
            throw LocalLogError.io("статистика \(image.lastPathComponent): \(error)")
        }
    }
}
