// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors
//
// Архив тома (`tar.gz`): экспорт всего тома из ext4-образа и развёртывание
// архива в новый том. Работает без запущенного Docker (данные тома — локальный
// ext4-стор на `data.img`), поэтому tar/gzip пишутся и читаются здесь, на
// iPhone, без гостя.

import CZlib
import Ext4Kit
import Foundation
import OCIKit

/// Ошибка экспорта/импорта тома архивом (тексты — для плашки, по-русски).
public enum VolumeArchiveError: Error, LocalizedError, Equatable, CustomStringConvertible {
    /// Архив не tar/gzip или обрывается на середине.
    case corrupted(String)
    /// Путь или симлинк в архиве выходит за корень тома.
    case unsafePath(String)
    /// Архив или файл в нём больше разумного лимита.
    case tooLarge(String)
    /// Тип записи/имя, которое некуда положить в том.
    case unsupported(String)
    /// Ошибка чтения/записи архива или тома.
    case io(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .corrupted(let detail):
            return detail.isEmpty ? "архив повреждён" : "архив повреждён: \(detail)"
        case .unsafePath(let path):
            return "в архиве недопустимый путь: \(path)"
        case .tooLarge(let message):
            return message
        case .unsupported(let message):
            return message
        case .io(let message):
            return "тома на диске устройства: \(message)"
        }
    }
}

/// Экспорт и импорт тома в `tar.gz` (`tar` без сжатия при импорте тоже читается).
public enum VolumeArchive {
    /// Распакованный tar ограничен: защита от «тар-бомбы» и от случайного
    /// гигабайтного архива, который не поместится на `data.img`.
    public static let maxTarBytes: Int64 = 8 << 30
    /// Один файл в архиве.
    public static let maxEntryBytes: Int64 = 4 << 30
    /// Число записей в архиве.
    public static let maxEntries = 200_000
    /// Файлы до этого размера пишутся в ext4 одним куском из памяти.
    static let inMemoryWriteLimit = 8 << 20

    // MARK: - Экспорт

    /// Упаковать весь том (`root` на ext4) в `tar.gz` по пути `url`. Пути в
    /// архиве — от корня тома (`dir/file.txt`), файлы/каталоги/симлинки, права
    /// и mtime из ext4. Служебные каталоги стора (`/volumes`, `/volume-meta`)
    /// в архив не попадают: обход начинается с корня тома.
    public static func write(volume: Ext4Volume, root: String, to url: URL) throws {
        let writer = try TarGzipWriter(url: url)
        do {
            try walk(volume: volume, path: root, relative: "", writer: writer)
            try writer.writeEndOfArchive()
            try writer.finish()
        } catch {
            writer.abort()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func walk(
        volume: Ext4Volume,
        path: String,
        relative: String,
        writer: TarGzipWriter
    ) throws {
        let entries = try volume.listDirectory(path).sorted { $0.name < $1.name }
        for entry in entries where entry.name != "." && entry.name != ".." {
            let childPath = path + "/" + entry.name
            let childRelative = relative.isEmpty ? entry.name : relative + "/" + entry.name
            let stat: Ext4FileStat
            do {
                stat = try volume.stat(childPath)
            } catch {
                throw VolumeArchiveError.io("не читается \(childRelative): \(error)")
            }
            let mode = Int(stat.permissions & 0o7777)
            if stat.isSymlink {
                let target = try volume.readLink(childPath)
                try writer.writeSymlink(path: childRelative, target: target, mode: mode, mtime: stat.mtime)
            } else if stat.isDirectory {
                try writer.writeDirectory(path: childRelative + "/", mode: mode, mtime: stat.mtime)
                try walk(volume: volume, path: childPath, relative: childRelative, writer: writer)
            } else if stat.isRegular {
                guard Int64(stat.size) <= maxEntryBytes else {
                    throw VolumeArchiveError.tooLarge(
                        "файл \(childRelative) больше \(maxEntryBytes >> 20) МиБ — том архивом не экспортируется"
                    )
                }
                try writer.beginFile(path: childRelative, size: Int64(stat.size), mode: mode, mtime: stat.mtime)
                try volume.readFileChunks(childPath, chunkSize: 256 * 1024) { chunk in
                    try writer.appendPayload(chunk)
                }
                try writer.endFile()
            }
            // Устройства, сокеты и fifo в томах приложений не встречаются.
        }
    }

    // MARK: - Импорт

    /// Развернуть архив (`tar.gz`, `tgz` или `tar`) в корень тома `root`.
    /// Все записи проверяются до записи: путь только относительный и без `..`,
    /// симлинки — только внутрь тома, размер и число записей ограничены.
    public static func unpack(archiveAt url: URL, into volume: Ext4Volume, root: String) throws {
        let manager = FileManager.default
        let workDir = manager.temporaryDirectory
            .appendingPathComponent("stead-volume-import-\(UUID().uuidString)")
        try manager.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: workDir) }

        let tarURL = workDir.appendingPathComponent("volume.tar")
        let head: [UInt8]
        do {
            head = try LayerFileStream.prefix(of: url, count: 2)
        } catch {
            throw VolumeArchiveError.io("не удалось прочитать архив: \(url.lastPathComponent)")
        }
        if head.count == 2 && head[0] == 0x1F && head[1] == 0x8B {
            do {
                _ = try LayerFileStream.gunzip(from: url, to: tarURL)
            } catch {
                throw VolumeArchiveError.corrupted("gzip-поток не читается")
            }
        } else {
            do {
                try manager.copyItem(at: url, to: tarURL)
            } catch {
                throw VolumeArchiveError.io("не удалось прочитать архив: \(url.lastPathComponent)")
            }
        }
        let tarSize = Int(
            (try? manager.attributesOfItem(atPath: tarURL.path)[.size] as? NSNumber)?.intValue ?? 0
        )
        guard tarSize > 0 else { throw VolumeArchiveError.corrupted("архив пуст") }
        // tar — поток блоков по 512 байт: размер не кратен 512 (или меньше
        // одного блока) значит, что это не tar или он обрезан.
        guard tarSize >= 512, tarSize % 512 == 0 else {
            throw VolumeArchiveError.corrupted("размер архива не кратен 512 байтам")
        }
        guard Int64(tarSize) <= maxTarBytes else {
            throw VolumeArchiveError.tooLarge(
                "архив больше \(maxTarBytes >> 20) МиБ — слишком большой для импорта"
            )
        }
        let entries: [TarEntry]
        do {
            entries = try TarParser.parse(fileAt: tarURL, size: tarSize)
        } catch {
            throw VolumeArchiveError.corrupted("tar не разбирается")
        }
        guard entries.count <= maxEntries else {
            throw VolumeArchiveError.tooLarge(
                "в архиве больше \(maxEntries) файлов — слишком много для импорта"
            )
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: tarURL)
        } catch {
            throw VolumeArchiveError.io("не удалось открыть архив для чтения")
        }
        defer { try? handle.close() }

        var knownDirectories: Set<String> = [""]
        var directoryMeta: [(path: String, mode: Int, mtime: UInt32)] = []
        var totalBytes: Int64 = 0
        var tempFileIndex = 0

        func ensureDirectories(_ path: String) throws {
            var current = ""
            for part in path.split(separator: "/") {
                current = current.isEmpty ? String(part) : current + "/" + String(part)
                if knownDirectories.contains(current) { continue }
                let full = root + "/" + current
                if !volume.exists(full) {
                    try volume.mkdir(full)
                    try? volume.setMode(full, mode: 0o755)
                }
                knownDirectories.insert(current)
            }
        }

        for entry in entries {
            let normalized = try normalizedArchivePath(entry.path)
            switch entry.kind {
            case .directory:
                if normalized.isEmpty { continue }
                try ensureDirectories(normalized)
                directoryMeta.append((normalized, Int(entry.mode & 0o7777), archiveTime(entry.mtime)))
            case .file:
                guard !normalized.isEmpty else { throw VolumeArchiveError.unsafePath(entry.path) }
                let payloadCount = entry.payload.count
                guard Int64(payloadCount) <= maxEntryBytes else {
                    throw VolumeArchiveError.tooLarge("файл \(normalized) больше лимита импорта")
                }
                totalBytes += Int64(payloadCount)
                guard totalBytes <= maxTarBytes else {
                    throw VolumeArchiveError.tooLarge(
                        "распакованный том больше \(maxTarBytes >> 20) МиБ — слишком большой для импорта"
                    )
                }
                try ensureDirectories(parentDirectory(normalized))
                let destination = root + "/" + normalized
                if volume.isDirectory(destination) {
                    throw VolumeArchiveError.corrupted("в архиве файл \(normalized) вместо каталога")
                }
                if payloadCount <= inMemoryWriteLimit {
                    let data = try payloadData(handle: handle, range: entry.payload)
                    try volume.writeFile(destination, data: data)
                } else {
                    tempFileIndex += 1
                    let tempURL = workDir.appendingPathComponent("entry-\(tempFileIndex).bin")
                    try copyPayload(handle: handle, range: entry.payload, to: tempURL)
                    _ = try volume.writeFile(destination, streamFrom: tempURL)
                    try? manager.removeItem(at: tempURL)
                }
                try? volume.setMode(destination, mode: Int(entry.mode & 0o7777))
                if entry.mtime > 0 {
                    try? volume.setTimes(destination, mtime: archiveTime(entry.mtime))
                }
            case .symlink:
                guard !normalized.isEmpty else { throw VolumeArchiveError.unsafePath(entry.path) }
                try validateSymlinkTarget(entry.linkname, entryPath: normalized)
                try ensureDirectories(parentDirectory(normalized))
                let destination = root + "/" + normalized
                if volume.exists(destination) {
                    try? volume.removeFile(destination)
                }
                try volume.createSymlink(target: entry.linkname, at: destination)
            case .hardlink:
                guard !normalized.isEmpty else { throw VolumeArchiveError.unsafePath(entry.path) }
                let target = try normalizedArchivePath(entry.linkname)
                guard !target.isEmpty else { throw VolumeArchiveError.unsafePath(entry.path) }
                let source = root + "/" + target
                guard volume.exists(source), !volume.isDirectory(source) else {
                    throw VolumeArchiveError.corrupted("жёсткая ссылка \(normalized) на отсутствующий файл \(target)")
                }
                try ensureDirectories(parentDirectory(normalized))
                let destination = root + "/" + normalized
                if volume.exists(destination) {
                    try? volume.removeFile(destination)
                }
                try volume.createHardlink(from: source, to: destination)
            case .other:
                // Устройства/fifo/сокеты в том не переносятся — пропускаем.
                continue
            }
        }

        // Каталогам возвращаем права и время из архива после того, как в них
        // появились дети (mkdir меняет mtime родителя). Глубокие — первыми.
        for item in directoryMeta.sorted(by: { $0.path.count > $1.path.count }) {
            let full = root + "/" + item.path
            guard volume.isDirectory(full) else { continue }
            if item.mode != 0 { try? volume.setMode(full, mode: item.mode) }
            if item.mtime > 0 { try? volume.setTimes(full, mtime: item.mtime) }
        }
    }

    // MARK: - Пути и байты

    /// Путь записи tar → путь относительно корня тома. Абсолютные пути, `..` и
    /// NUL запрещены; `./` и пустые сегменты отбрасываются, хвостовой `/`
    /// (каталог) не часть имени.
    static func normalizedArchivePath(_ raw: String) throws -> String {
        guard !raw.contains("\0") else { throw VolumeArchiveError.unsafePath(raw) }
        var text = raw
        while text.hasSuffix("/") { text.removeLast() }
        if text.isEmpty || text == "." { return "" }
        guard !text.hasPrefix("/") else { throw VolumeArchiveError.unsafePath(raw) }
        var parts: [String] = []
        for segment in text.split(separator: "/", omittingEmptySubsequences: false) {
            if segment.isEmpty || segment == "." { continue }
            if segment == ".." { throw VolumeArchiveError.unsafePath(raw) }
            guard segment.utf8.count <= 255 else {
                throw VolumeArchiveError.unsupported("слишком длинное имя в архиве: \(String(segment.prefix(40)))…")
            }
            parts.append(String(segment))
        }
        return parts.joined(separator: "/")
    }

    /// Время записи архива (секунды) → unix-время ext4.
    private static func archiveTime(_ value: Double) -> UInt32 {
        guard value > 0 else { return 0 }
        return UInt32(min(value, Double(UInt32.max)))
    }

    private static func parentDirectory(_ path: String) -> String {
        guard let index = path.lastIndex(of: "/") else { return "" }
        return String(path[..<index])
    }

    /// Цель симлинка должна оставаться внутри тома: только относительный путь,
    /// который после разбора `..` не поднимается выше корня.
    static func validateSymlinkTarget(_ target: String, entryPath: String) throws {
        guard !target.isEmpty, !target.hasPrefix("/"), !target.contains("\0") else {
            throw VolumeArchiveError.unsafePath("\(entryPath) → \(target)")
        }
        let depth = entryPath.split(separator: "/").count - 1
        var level = max(0, depth)
        for segment in target.split(separator: "/", omittingEmptySubsequences: false) {
            if segment.isEmpty || segment == "." { continue }
            if segment == ".." {
                level -= 1
                if level < 0 { throw VolumeArchiveError.unsafePath("\(entryPath) → \(target)") }
            } else {
                level += 1
            }
        }
    }

    private static func payloadData(handle: FileHandle, range: Range<Int>) throws -> Data {
        guard range.count > 0 else { return Data() }
        do {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            guard let data = try handle.read(upToCount: range.count), data.count == range.count else {
                throw VolumeArchiveError.corrupted("файл в архиве обрывается")
            }
            return data
        } catch let error as VolumeArchiveError {
            throw error
        } catch {
            throw VolumeArchiveError.io("не удалось прочитать файл из архива")
        }
    }

    /// Большой файл из архива: байты копируются во временный файл кусками,
    /// чтобы не держать его целиком в памяти iPhone.
    private static func copyPayload(handle: FileHandle, range: Range<Int>, to url: URL) throws {
        let manager = FileManager.default
        try? manager.removeItem(at: url)
        guard manager.createFile(atPath: url.path, contents: nil),
              let output = try? FileHandle(forWritingTo: url) else {
            throw VolumeArchiveError.io("не удалось создать временный файл")
        }
        defer { try? output.close() }
        do {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            var remaining = range.count
            while remaining > 0 {
                let step = min(256 * 1024, remaining)
                guard let chunk = try handle.read(upToCount: step), !chunk.isEmpty else {
                    throw VolumeArchiveError.corrupted("файл в архиве обрывается")
                }
                try output.write(contentsOf: chunk)
                remaining -= chunk.count
            }
        } catch let error as VolumeArchiveError {
            throw error
        } catch {
            throw VolumeArchiveError.io("не удалось прочитать файл из архива")
        }
    }
}

// MARK: - Запись tar.gz

/// Потоковый писатель `tar.gz`: tar-заголовки и содержимое файлов сжимаются
/// gzip-потоком (zlib, windowBits 15+16) и пишутся в файл кусками, поэтому
/// экспорт большого тома не держит его в памяти.
final class TarGzipWriter {
    private var stream = z_stream()
    private let handle: FileHandle
    private var output: [UInt8]
    private var started = false
    private var finished = false
    private var payloadRemaining = 0
    private var payloadPadding = 0
    private var paxCounter = 0

    init(url: URL) throws {
        let manager = FileManager.default
        try? manager.removeItem(at: url)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard manager.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url) else {
            throw VolumeArchiveError.io("не удалось создать архив \(url.lastPathComponent)")
        }
        self.handle = handle
        self.output = [UInt8](repeating: 0, count: 256 * 1024)
    }

    deinit {
        abort()
    }

    // MARK: Записи tar

    func writeDirectory(path: String, mode: Int, mtime: UInt32) throws {
        try writeHeader(name: path, typeflag: UInt8(ascii: "5"), mode: mode, mtime: mtime, size: 0, linkname: "")
    }

    func writeSymlink(path: String, target: String, mode: Int, mtime: UInt32) throws {
        try writeHeader(name: path, typeflag: UInt8(ascii: "2"), mode: mode, mtime: mtime, size: 0, linkname: target)
    }

    /// Заголовок файла; дальше идут куски содержимого (`appendPayload`) и `endFile`.
    func beginFile(path: String, size: Int64, mode: Int, mtime: UInt32) throws {
        guard payloadRemaining == 0, payloadPadding == 0 else {
            throw VolumeArchiveError.io("нарушен порядок записей архива")
        }
        try writeHeader(name: path, typeflag: UInt8(ascii: "0"), mode: mode, mtime: mtime, size: size, linkname: "")
        payloadRemaining = Int(size)
        payloadPadding = Int((512 - Int(size % 512)) % 512)
    }

    func appendPayload(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard data.count <= payloadRemaining else {
            throw VolumeArchiveError.io("файл вырос во время экспорта")
        }
        try write(data)
        payloadRemaining -= data.count
    }

    func endFile() throws {
        guard payloadRemaining == 0 else {
            throw VolumeArchiveError.io("файл изменился во время экспорта")
        }
        if payloadPadding > 0 {
            try write([UInt8](repeating: 0, count: payloadPadding))
            payloadPadding = 0
        }
    }

    /// Два нулевых блока в конце tar-потока.
    func writeEndOfArchive() throws {
        try write([UInt8](repeating: 0, count: 1024))
    }

    // MARK: Заголовок

    private func writeHeader(
        name: String,
        typeflag: UInt8,
        mode: Int,
        mtime: UInt32,
        size: Int64,
        linkname: String
    ) throws {
        var entryName = name
        var entryLink = linkname
        // Длинные имена (и длинные цели симлинков) — через PAX-заголовок.
        if name.utf8.count > 100 || linkname.utf8.count > 100 {
            var records = ""
            if name.utf8.count > 100 {
                records += paxRecord(key: "path", value: name)
                entryName = String(decoding: Array(name.utf8.prefix(100)), as: UTF8.self)
            }
            if linkname.utf8.count > 100 {
                records += paxRecord(key: "linkpath", value: linkname)
                entryLink = String(decoding: Array(linkname.utf8.prefix(100)), as: UTF8.self)
            }
            let payload = Array(records.utf8)
            paxCounter += 1
            let paxName = "PaxHeaders/entry-\(paxCounter)"
            let paxHeader = try buildHeader(
                name: String(paxName.prefix(90)),
                typeflag: UInt8(ascii: "x"),
                mode: 0o644,
                mtime: mtime,
                size: Int64(payload.count),
                linkname: ""
            )
            try write(paxHeader)
            try write(payload)
            try writePadding(for: payload.count)
        }
        let header = try buildHeader(
            name: entryName,
            typeflag: typeflag,
            mode: mode,
            mtime: mtime,
            size: size,
            linkname: entryLink
        )
        try write(header)
    }

    private func buildHeader(
        name: String,
        typeflag: UInt8,
        mode: Int,
        mtime: UInt32,
        size: Int64,
        linkname: String
    ) throws -> [UInt8] {
        let nameBytes = Array(name.utf8)
        let linkBytes = Array(linkname.utf8)
        guard nameBytes.count <= 100 else {
            throw VolumeArchiveError.unsupported("слишком длинное имя файла в томе: \(name.prefix(60))…")
        }
        guard linkBytes.count <= 100 else {
            throw VolumeArchiveError.unsupported("слишком длинная ссылка в томе: \(linkname.prefix(60))…")
        }
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ bytes: [UInt8], at offset: Int) {
            for (index, byte) in bytes.enumerated() where offset + index < 512 {
                header[offset + index] = byte
            }
        }
        put(nameBytes, at: 0)
        put(octal(Int64(mode & 0o7777), width: 8), at: 100)
        put(octal(0, width: 8), at: 108) // uid
        put(octal(0, width: 8), at: 116) // gid
        put(octal(size, width: 12), at: 124)
        put(octal(Int64(mtime), width: 12), at: 136)
        put([UInt8](repeating: 32, count: 8), at: 148) // контрольная сумма — пробелы на время счёта
        header[156] = typeflag
        put(linkBytes, at: 157)
        put(Array("ustar\0".utf8), at: 257)
        put(Array("00".utf8), at: 263)
        put(Array("root".utf8), at: 265)  // uname
        put(Array("root".utf8), at: 297)  // gname
        put(octal(0, width: 8), at: 329)  // devmajor
        put(octal(0, width: 8), at: 337)  // devminor
        var sum = 0
        for byte in header { sum += Int(byte) }
        // 6 восьмеричных цифр, NUL, пробел.
        put(octal(Int64(sum), width: 7), at: 148)
        header[155] = 32
        return header
    }

    private func writePadding(for size: Int) throws {
        let padding = (512 - (size % 512)) % 512
        if padding > 0 {
            try write([UInt8](repeating: 0, count: padding))
        }
    }

    private func paxRecord(key: String, value: String) -> String {
        // Формат PAX: "<длина> <ключ>=<значение>\n", где длина — байты всего
        // рекорда, включая сами цифры длины.
        let body = " \(key)=\(value)\n"
        let bodyBytes = body.utf8.count
        var total = bodyBytes + 1
        while String(total).utf8.count + bodyBytes != total {
            total = String(total).utf8.count + bodyBytes
        }
        return String(total) + body
    }

    private func octal(_ value: Int64, width: Int) -> [UInt8] {
        let digits = String(max(0, value), radix: 8)
        let zeros = max(0, width - 1 - digits.count)
        return Array((String(repeating: "0", count: zeros) + digits).utf8) + [0]
    }

    // MARK: Поток

    func write(_ bytes: [UInt8]) throws {
        try write(Data(bytes))
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try start()
        do {
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(raw.count)
                try drain(finish: false)
            }
        } catch let error as VolumeArchiveError {
            throw error
        } catch {
            throw VolumeArchiveError.io("сжатие архива: \(error)")
        }
    }

    func finish() throws {
        try start()
        try drain(finish: true)
        deflateEnd(&stream)
        started = false
        finished = true
        do {
            try handle.close()
        } catch {
            throw VolumeArchiveError.io("не удалось закрыть архив")
        }
    }

    func abort() {
        if started && !finished {
            deflateEnd(&stream)
            started = false
        }
        if !finished {
            finished = true
            try? handle.close()
        }
    }

    private func start() throws {
        guard !started, !finished else {
            if finished { throw VolumeArchiveError.io("архив уже закрыт") }
            return
        }
        let rc = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16, // gzip-обёртка
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard rc == Z_OK else { throw VolumeArchiveError.io("zlib не инициализируется (код \(rc))") }
        started = true
    }

    private func drain(finish: Bool) throws {
        try output.withUnsafeMutableBufferPointer { buffer in
            while true {
                stream.next_out = buffer.baseAddress
                stream.avail_out = uInt(buffer.count)
                let rc = deflate(&stream, finish ? Z_FINISH : Z_NO_FLUSH)
                if rc == Z_STREAM_ERROR {
                    throw VolumeArchiveError.io("сжатие архива: ошибка zlib")
                }
                let produced = buffer.count - Int(stream.avail_out)
                if produced > 0 {
                    do {
                        try handle.write(contentsOf: Data(buffer[0..<produced]))
                    } catch {
                        throw VolumeArchiveError.io("не удалось записать архив")
                    }
                }
                if finish {
                    if rc == Z_STREAM_END { break }
                } else if stream.avail_in == 0 {
                    break
                }
            }
        }
    }
}
