import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// Что перетаскиваем с плитки приложения: внутри Stead — `id` для группировки
/// в папки, а в другое приложение (Telegram, Заметки и т.п.) — текст настроек,
/// тот же, что отдаёт «Поделиться настройками».
///
/// Внутренний дроп (`dropDestination(for: AppDragPayload.self)`) читает
/// JSON-представление, внешние приложения получают обычный текст.
struct AppDragPayload: Transferable, Codable, Sendable {
    let id: String
    let text: String

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.text)
        CodableRepresentation(for: AppDragPayload.self, contentType: .json)
    }
}
