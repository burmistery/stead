import Foundation

/// Ошибка самостоятельного выхода приложения (Docker: `Exited (N)`, N ≠ 0).
/// Красный индикатор и баннер «Приложение вылетело» должны жить, пока
/// пользователь не заметит ошибку: не запустит приложение снова и не откроет
/// его настройки. Запись переживает выключение ядра и перезапуск Stead, чтобы
/// индикатор не мигал, когда Docker временно недоступен.
@MainActor
final class ExitNoticeStore: ObservableObject {
    static let shared = ExitNoticeStore()

    struct Notice: Codable, Equatable {
        /// Код выхода Docker (`Exited (N)`); `nil` — ошибка запуска без
        /// контейнера/кода выхода (например, образ не найден).
        var code: Int?
        var acknowledged: Bool
        var at: Date
    }

    @Published private(set) var notices: [String: Notice] = [:]

    private let defaultsKey = "stead.exitErrorNotices.v1"

    private init() {
        load()
    }

    func notice(for id: String) -> Notice? {
        notices[id]
    }

    /// Запомнить новые самостоятельные выходы и снять уведомления с
    /// приложений, которые сейчас работают. Уже замеченные ошибки не
    /// возвращаются, пока приложение не запустят заново (`resolve`).
    func apply(exited: [String: Int], errored: Set<String> = [], running: Set<String>) {
        var changed = false
        for id in running where notices[id] != nil {
            notices.removeValue(forKey: id)
            changed = true
        }
        for (id, code) in exited where notices[id] == nil {
            notices[id] = Notice(code: code, acknowledged: false, at: Date())
            changed = true
        }
        for id in errored where notices[id] == nil {
            notices[id] = Notice(code: nil, acknowledged: false, at: Date())
            changed = true
        }
        if changed { save() }
    }

    /// Отметить ошибку замеченной (например, когда пользователь открыл
    /// настройки приложения). Сам код выхода остаётся для баннера, пока
    /// приложение не запустят заново. `force` создаёт запись для ошибки
    /// запуска без кода выхода (`--code == nil`).
    func acknowledge(_ id: String, code: Int? = nil, force: Bool = false) {
        if var existing = notices[id] {
            guard !existing.acknowledged else { return }
            existing.acknowledged = true
            notices[id] = existing
            save()
        } else if let code {
            notices[id] = Notice(code: code, acknowledged: true, at: Date())
            save()
        } else if force {
            notices[id] = Notice(code: nil, acknowledged: true, at: Date())
            save()
        }
    }

    /// Запуск приложения снимает прежнюю ошибку: если оно снова завершится
    /// с ненулевым кодом, это будет новая, ещё не замеченная ошибка.
    func resolve(_ ids: [String]) {
        var changed = false
        for id in ids where notices[id] != nil {
            notices.removeValue(forKey: id)
            changed = true
        }
        if changed { save() }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: Notice].self, from: data)
        else { return }
        notices = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(notices) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
