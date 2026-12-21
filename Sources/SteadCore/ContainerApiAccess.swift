import Foundation

/// Доступ контейнера к Docker API движка (настройка контейнера «Доступ к
/// Docker API»). Обычному контейнеру группы видны и доступны только объекты
/// его группы; контейнер с меткой `stead.dockerApi=full` получает полный
/// доступ, как приложение (кроме служебных маршрутов `/_stead/*`) — это нужно
/// Portainer и другим клиентам Docker API. Гостевой агент читает метку у
/// контейнера (`guest/agent/scope.go`).
public enum ContainerApiAccess {
    public static let label = "stead.dockerApi"
    public static let fullValue = "full"

    public static func isFull(labels: [String: String]) -> Bool {
        labels[label]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == fullValue
    }

    /// Метки с учётом настройки: включённая ставит `stead.dockerApi=full`,
    /// выключенная убирает метку.
    public static func labels(_ labels: [String: String], full: Bool) -> [String: String] {
        var result = labels
        if full {
            result[label] = fullValue
        } else {
            result.removeValue(forKey: label)
        }
        return result
    }
}
