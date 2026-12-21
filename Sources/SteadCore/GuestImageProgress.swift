import Foundation
import DockerAPIKit

/// Что показывает интерфейс во время подготовки образа в ядре: отдельно
/// скачивание слоёв и отдельно распаковку в снапшоты, чтобы полоса прогресса
/// не застывала на 99 %, пока идёт долгая распаковка.
public struct GuestImageProgressDisplay: Equatable, Sendable {
    public let progress: DockerPullProgress
    public let isUnpacking: Bool
    public let unpacked: Int
    public let unpackTotal: Int
    public let operationStage: String

    public init(
        progress: DockerPullProgress,
        isUnpacking: Bool,
        unpacked: Int,
        unpackTotal: Int,
        operationStage: String
    ) {
        self.progress = progress
        self.isUnpacking = isUnpacking
        self.unpacked = unpacked
        self.unpackTotal = unpackTotal
        self.operationStage = operationStage
    }
}

/// Правила разбора прогресса гостевого агента. Агент присылает строки Docker
/// API NDJSON: при скачивании — `progressDetail` по слоям, при распаковке —
/// заголовок «распаковываю слои: K из N, прошло M:SS, ~осталось R:SS».
public enum GuestImageProgressPolicy {
    /// Доля прогресса, отведённая скачиванию; остальное — распаковке.
    public static let downloadShare = 0.4

    private static let countsRegex = try? NSRegularExpression(
        pattern: "(\\d+)\\s+из\\s+(\\d+)"
    )

    public static func unpackCounts(from text: String) -> (done: Int, total: Int)? {
        guard let regex = countsRegex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges >= 3,
              let doneRange = Range(match.range(at: 1), in: text),
              let totalRange = Range(match.range(at: 2), in: text),
              let done = Int(text[doneRange]),
              let total = Int(text[totalRange]),
              total > 0 else {
            return nil
        }
        return (max(0, min(done, total)), total)
    }

    public static func isUnpackingStatus(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("распаковываю") || lower.contains("слои скачаны")
    }

    public static func display(
        _ value: DockerPullProgress,
        reference: String
    ) -> GuestImageProgressDisplay {
        let isUnpacking = isUnpackingStatus(value.statusText)
        if isUnpacking {
            let counts = unpackCounts(from: value.statusText)
            let done = counts?.done ?? value.layersDone
            let total = counts?.total ?? value.layersKnown
            let ratio: Double
            if total > 0 {
                ratio = min(1, max(0, Double(done) / Double(total)))
            } else {
                ratio = 0
            }
            let fraction = downloadShare + (1 - downloadShare) * ratio
            let adapted = DockerPullProgress(
                downloadedBytes: value.downloadedBytes,
                totalBytes: value.totalBytes,
                fraction: min(1, fraction),
                layersDone: total > 0 ? done : value.layersDone,
                layersKnown: total > 0 ? total : value.layersKnown,
                statusText: value.statusText
            )
            return GuestImageProgressDisplay(
                progress: adapted,
                isUnpacking: true,
                unpacked: done,
                unpackTotal: total,
                operationStage: "распаковываю \(reference)"
            )
        }
        let downloadedFraction: Double
        if value.totalBytes > 0 {
            downloadedFraction = min(1, max(0, Double(value.downloadedBytes) / Double(value.totalBytes)))
        } else if value.fraction > 0 {
            downloadedFraction = min(1, max(0, value.fraction / 0.99))
        } else {
            downloadedFraction = 0
        }
        let adapted = DockerPullProgress(
            downloadedBytes: value.downloadedBytes,
            totalBytes: value.totalBytes,
            fraction: min(1, downloadShare * downloadedFraction),
            layersDone: value.layersDone,
            layersKnown: value.layersKnown,
            statusText: value.statusText
        )
        return GuestImageProgressDisplay(
            progress: adapted,
            isUnpacking: false,
            unpacked: 0,
            unpackTotal: 0,
            operationStage: "скачиваю \(reference)"
        )
    }

    /// Согласование слова «слой» с числом: 1 слой, 2 слоя, 5 слоёв, 22 слоя.
    public static func layersWord(_ count: Int) -> String {
        let mod100 = count % 100
        if (11...14).contains(mod100) { return "слоёв" }
        switch count % 10 {
        case 1: return "слой"
        case 2...4: return "слоя"
        default: return "слоёв"
        }
    }

    /// Строка для журнала в начале распаковки (один раз на образ).
    public static func unpackStartLog(reference: String, display: GuestImageProgressDisplay) -> String {
        if display.unpackTotal > 0 {
            return "образ \(reference): слои скачаны, распаковываю \(display.unpackTotal) \(layersWord(display.unpackTotal))"
        }
        return "образ \(reference): слои скачаны, распаковываю"
    }
}
