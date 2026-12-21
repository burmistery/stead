import Foundation

/// Когда Stead запускает ядро (настройка «Запуск ядра» в параметрах ядра).
enum EngineLaunchMode: String, CaseIterable, Identifiable {
    /// Ядро стартует при открытии Stead и не выключается после остановки приложений.
    case withApp
    /// Как раньше: ядро поднимается при запуске приложения или кнопкой и
    /// выключается после остановки последнего приложения.
    case onApp

    static let defaultsKey = "stead.engineLaunchMode.v1"

    var id: String { rawValue }

    static var current: EngineLaunchMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = EngineLaunchMode(rawValue: raw) else { return .onApp }
        return mode
    }

    static func set(_ mode: EngineLaunchMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: defaultsKey)
    }
}
