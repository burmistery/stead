// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Отделяет пользовательские env/команду подхваченного контейнера от
/// значений, унаследованных от образа. Docker inspect контейнера возвращает
/// уже склеенный конфиг (`Env`/`Cmd` образа + HOSTNAME движка + правки
/// пользователя), поэтому для формы настроек нужны только реальные правки.
public enum AdoptedContainerDefaults {
    /// Оставить только записи, которых нет в env образа; `HOSTNAME=...`
    /// отбрасывается всегда (его добавляет движок, форма его не задаёт).
    public static func filteredEnvironment(
        _ environment: [String],
        imageEnvironment: [String]
    ) -> [String] {
        let imageEntries = Set(imageEnvironment)
        return environment.filter { entry in
            let key = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map(String.init) ?? entry
            if key == "HOSTNAME" { return false }
            return !imageEntries.contains(entry)
        }
    }

    /// Оставить команду пользователя; если она совпадает с Cmd образа,
    /// вернуть пустой список — форма покажет «из образа».
    public static func command(
        _ command: [String],
        imageCommand: [String]
    ) -> [String] {
        guard !command.isEmpty else { return [] }
        return command == imageCommand ? [] : command
    }
}
