// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Имя контейнера внутри Docker. Пользовательские имена приложений могут
/// совпадать (`LocalContainer.id` — единственный идентификатор), а Docker
/// требует уникальное имя: при совпадении добавляем хвост из id.
public enum DockerContainerNaming {
    public static let maxLength = 64

    /// Убрать ведущий `/` из имени, как его отдаёт Docker API (`/web` → `web`).
    public static func normalized(_ raw: String) -> String {
        raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
    }

    /// Собрать уникальное имя: `base`, если оно свободно, иначе
    /// `<base>-<id8>` (детерминированно от `localID`). Результат не длиннее
    /// 64 символов и не пустой.
    public static func uniqueName(
        base rawBase: String,
        localID: String,
        taken rawTaken: Set<String>
    ) -> String {
        let trimmed = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "container" : trimmed
        let taken = Set(rawTaken.map(normalized))
        if !taken.contains(base) { return String(base.prefix(maxLength)) }

        let suffix = "-" + shortSuffix(localID)
        func makeCandidate(_ tail: String) -> String {
            let headLength = max(1, maxLength - tail.count)
            return String(base.prefix(headLength)) + tail
        }
        var candidate = makeCandidate(suffix)
        var counter = 2
        while taken.contains(candidate) {
            candidate = makeCandidate("\(suffix)-\(counter)")
            counter += 1
        }
        return candidate
    }

    private static func shortSuffix(_ id: String) -> String {
        let allowed = id.lowercased().unicodeScalars.filter { scalar in
            (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
        }
        let text = String(String.UnicodeScalarView(allowed))
        let picked = String(text.prefix(8))
        return picked.isEmpty ? "stead" : picked
    }
}
