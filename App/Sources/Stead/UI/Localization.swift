import Foundation

/// Перевод строки по таблице `Localizable.strings` выбранной в iOS локали
/// (Настройки → Stead → Язык). Для русского языка ключ совпадает с текстом,
/// поэтому непереведённая строка остаётся русской.
func loc(_ key: String) -> String {
    NSLocalizedString(userFacingImageLookupText(key), comment: "")
}

/// Ошибка скачивания образа не должна утверждать, что он в закрытом реестре
/// или требует входа: по ответу реестра это часто неотличимо от «образа нет»
/// (например, у образа нет сборки linux/arm64). Владелец (21.12): показываем
/// просто «Не удалось найти образ».
private func userFacingImageLookupText(_ text: String) -> String {
    let lower = text.lowercased()
    if text.contains("закрытом реестре")
        || text.contains("нужны учётные данные")
        || text.contains("нет в реестре")
        || text.contains("Нет доступа к образу")
        || text.contains("нет версии для")
        || text.contains("нет манифеста")
        || lower.contains("аутентификац")
        || lower.contains("нужна авторизац") {
        return "Не удалось найти образ"
    }
    return text
}

/// Перевод строки-формата с подстановкой аргументов.
func loc(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), arguments: arguments)
}
