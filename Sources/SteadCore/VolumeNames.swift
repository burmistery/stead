import Foundation
import DockerAPIKit

/// Правила отображаемых и внутренних имён томов.
///
/// Пользователь вводит любое непустое имя (кириллица, пробелы, регистр,
/// знаки, эмодзи); для Docker создаётся валидное ASCII-имя `stead-vol-<id>`.
/// Отображаемое имя хранится в метке тома `stead.name` и в резервной карте
/// `внутреннее → отображаемое`.
public enum VolumeNames {
    public static let labelKey = "stead.name"
    public static let internalPrefix = "stead-vol-"
    public static let maxDisplayLength = 80
    public static let defaultsKey = "stead.volumeDisplayNames.v1"

    /// Ошибка для поля создания тома; `nil` — имя допустимо.
    public static func displayNameError(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Укажите имя тома" }
        if trimmed.count > maxDisplayLength {
            return "Имя тома не длиннее \(maxDisplayLength) символов"
        }
        return nil
    }

    /// Обрезанное отображаемое имя или `nil`, если имя недопустимо.
    public static func normalizedDisplayName(_ raw: String) -> String? {
        guard displayNameError(raw) == nil else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Отображаемое имя из меток тома (`stead.name`).
    public static func displayName(inLabels labels: [String: String]) -> String? {
        guard let value = labels[labelKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    /// Внутреннее имя `stead-vol-<id>`: ASCII lowercase, цифры, `-`. При
    /// совпадении с существующим именем добавляется числовой суффикс.
    public static func newInternalName(
        existing: Set<String>,
        id: String = UUID().uuidString
    ) -> String {
        let ascii = id.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let stem = ascii.prefix(12)
        let suffix = stem.isEmpty ? "volume" : String(stem)
        var candidate = internalPrefix + suffix
        var index = 2
        while existing.contains(candidate) || !isValidInternalName(candidate) {
            candidate = internalPrefix + suffix + "-" + String(index)
            index += 1
        }
        return candidate
    }

    /// Допустимое имя тома Docker/локального стора (латиница, цифры, `_`, `.`, `-`).
    public static func isValidInternalName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 128 else {
            return false
        }
        for scalar in name.unicodeScalars {
            let value = scalar.value
            let letters = (value >= 97 && value <= 122) || (value >= 65 && value <= 90)
            let digits = value >= 48 && value <= 57
            if letters || digits || value == 45 || value == 95 || value == 46 { continue }
            return false
        }
        return true
    }

    /// Отображаемое имя по внутреннему имени: метка `stead.name` → резервная
    /// карта → само имя (для старых томов без метки).
    public static func displayName(
        forDockerName name: String,
        volumes: [DockerVolume],
        map: [String: String] = [:]
    ) -> String {
        if let volume = volumes.first(where: { $0.name == name }) {
            return displayName(for: volume, map: map)
        }
        if let mapped = map[name], !mapped.isEmpty { return mapped }
        return name
    }

    /// Отображаемое имя тома: метка `stead.name` → резервная карта → имя тома.
    public static func displayName(for volume: DockerVolume, map: [String: String] = [:]) -> String {
        if let label = displayName(inLabels: volume.labels) { return label }
        if let mapped = map[volume.name], !mapped.isEmpty { return mapped }
        return volume.name
    }

    /// Разрешить введённое пользователем имя во внутреннее имя существующего
    /// тома. Понимает внутреннее имя, отображаемое имя (метка/карта) и старые
    /// валидные имена Docker; неизвестное отображаемое имя → `nil`.
    public static func internalName(
        forDisplayName raw: String,
        volumes: [DockerVolume],
        map: [String: String] = [:]
    ) -> String? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        if volumes.contains(where: { $0.name == input }) { return input }
        let byDisplay = volumes
            .filter { displayName(for: $0, map: map) == input }
            .map(\.name)
            .sorted()
        if let match = byDisplay.first { return match }
        let mapped = map
            .filter { $0.value == input }
            .map(\.key)
            .sorted()
        if let match = mapped.first { return match }
        if isValidInternalName(input) { return input }
        return nil
    }

    /// Метки тома с отображаемым именем (остальные метки сохраняются).
    public static func labels(
        addingDisplayName displayName: String,
        to labels: [String: String] = [:]
    ) -> [String: String] {
        var result = labels
        result[labelKey] = displayName
        return result
    }
}
