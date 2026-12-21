import Foundation

/// Каталог вариантов поддержки автора: ровно три consumable-товара App Store.
/// Порядок фиксирован: небольшая → средняя → большая поддержка. Цены задаёт
/// App Store Connect, в приложении показывается `Product.displayPrice`.
public enum SupportAuthorCatalog {
    public static let smallProductID = "dev.stead.app.support.small"
    public static let mediumProductID = "dev.stead.app.support.medium"
    public static let largeProductID = "dev.stead.app.support.large"

    /// Порядок запроса и показа вариантов.
    public static let productIDs: [String] = [smallProductID, mediumProductID, largeProductID]
}

/// Вариант поддержки, пригодный для показа в SwiftUI.
public struct SupportProduct: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let displayPrice: String

    public init(id: String, title: String, displayPrice: String) {
        self.id = id
        self.title = title
        self.displayPrice = displayPrice
    }
}

/// Состояние загрузки товаров из App Store.
public enum SupportLoadState: Equatable, Sendable {
    case idle
    case loading
    /// Все три товара загружены; список в `products`.
    case loaded
    /// App Store вернул пустой список: товары ещё не настроены или недоступны.
    case empty
    /// Сеть или StoreKit недоступны; текст можно показать пользователю.
    case failed(String)
}

/// Состояние покупки. `.purchasing` и `.pending` блокируют повторную покупку,
/// пока предыдущая не завершена.
public enum SupportPurchaseState: Equatable, Sendable {
    case idle
    case purchasing(productID: String)
    case pending(productID: String)
    case success(productID: String)
    case failed(String)

    /// Идёт оплата или покупка ждёт подтверждения — вторую начинать нельзя.
    public var isInFlight: Bool {
        switch self {
        case .purchasing, .pending: true
        case .idle, .success, .failed: false
        }
    }
}

/// Результат одной попытки покупки, приведённый к чистым данным (без StoreKit).
public enum SupportPurchaseOutcome: Equatable, Sendable {
    case success(productID: String)
    case cancelled
    case pending(productID: String)
    case failed(message: String)
}

/// Чистая логика поддержки автора: порядок товаров, переходы состояний и
/// тексты ошибок. Не зависит от StoreKit, тестируется на Linux.
public enum SupportAuthorLogic {
    public static let emptyLoadMessage = "Варианты поддержки пока недоступны. Попробуйте позже."
    public static let partialLoadMessage = "В App Store доступны не все варианты поддержки. Попробуйте позже."
    public static let purchaseUnavailableMessage = "Этот вариант поддержки сейчас недоступен. Обновите список и попробуйте ещё раз."
    public static let unavailableMessage = "Покупки в приложении недоступны на этом устройстве."
    public static let unverifiedMessage = "Не удалось подтвердить покупку. Попробуйте ещё раз."
    public static let unknownResultMessage = "Не удалось завершить покупку. Попробуйте ещё раз."
    public static let cancelledMessage = "Покупка отменена."

    /// Оставляет только известные товары поддержки, убирает дубли id и
    /// выстраивает их в порядке каталога small → medium → large.
    public static func orderedProducts(_ products: [SupportProduct]) -> [SupportProduct] {
        var byID: [String: SupportProduct] = [:]
        for product in products where byID[product.id] == nil {
            byID[product.id] = product
        }
        return SupportAuthorCatalog.productIDs.compactMap { byID[$0] }
    }

    /// Состояние загрузки по ответу StoreKit: пусто — товаров нет; не все три —
    /// ошибка конфигурации, чтобы не показывать неполный выбор; все три — готово.
    public static func loadState(for products: [SupportProduct]) -> SupportLoadState {
        let ordered = orderedProducts(products)
        if ordered.isEmpty { return .empty }
        if ordered.count < SupportAuthorCatalog.productIDs.count { return .failed(partialLoadMessage) }
        return .loaded
    }

    public static func state(after outcome: SupportPurchaseOutcome) -> SupportPurchaseState {
        switch outcome {
        case .success(let productID): .success(productID: productID)
        case .cancelled: .idle
        case .pending(let productID): .pending(productID: productID)
        case .failed(let message): .failed(message)
        }
    }

    /// Вторую покупку не начинаем, пока идёт оплата или предыдущая ждёт
    /// подтверждения; после успеха или ошибки повторить можно.
    public static func canStartPurchase(_ state: SupportPurchaseState) -> Bool {
        !state.isInFlight
    }

    /// Сброс терминального результата (успех/ошибка) в выбор; активную или
    /// ожидающую покупку сброс не трогает, иначе можно создать вторую.
    public static func resetPurchaseState(_ state: SupportPurchaseState) -> SupportPurchaseState {
        switch state {
        case .purchasing, .pending: state
        case .idle, .success, .failed: .idle
        }
    }

    public static func loadErrorMessage(for error: Error) -> String {
        message(prefix: "Не удалось загрузить варианты поддержки", error: error)
    }

    public static func purchaseErrorMessage(for error: Error) -> String {
        message(prefix: "Не удалось выполнить покупку", error: error)
    }

    private static func message(prefix: String, error: Error) -> String {
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty else { return "\(prefix). Попробуйте ещё раз." }
        return "\(prefix): \(description)"
    }
}
