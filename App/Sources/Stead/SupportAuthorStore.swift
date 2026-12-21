import Foundation
import Combine
import SteadCore
#if canImport(StoreKit)
import StoreKit
#endif

/// Сервис поддержки автора через StoreKit 2 (три consumable-товара).
///
/// Один экземпляр на приложение: `SupportAuthorStore.shared`. Не зависит от
/// ядра/Docker и `operationBusy` — покупка доступна при выключенном ядре.
/// Состояния и методы:
/// - `products: [SupportProduct]` — id, title, displayPrice (в порядке small→medium→large);
/// - `loadState: SupportLoadState` — `.idle/.loading/.loaded/.empty/.failed(String)`;
/// - `purchaseState: SupportPurchaseState` — `.idle/.purchasing/.pending/.success/.failed(String)`;
/// - `canPurchase` — можно ли начинать покупку сейчас;
/// - `loadProducts()` / `retryLoad()` — загрузить или повторить загрузку;
/// - `purchase(productID:)` — купить выбранный вариант;
/// - `resetPurchaseState()` — сбросить терминальный результат (успех/ошибку) в выбор.
@MainActor
final class SupportAuthorStore: ObservableObject {
    static let shared = SupportAuthorStore()

    @Published private(set) var products: [SupportProduct] = []
    @Published private(set) var loadState: SupportLoadState = .idle
    @Published private(set) var purchaseState: SupportPurchaseState = .idle

    #if canImport(StoreKit)
    private var storeKitProducts: [String: Product] = [:]
    private var transactionUpdatesTask: Task<Void, Never>?
    #endif

    private init() {}

    /// Можно ли сейчас запустить покупку: не идёт оплата и нет ожидающей.
    var canPurchase: Bool {
        SupportAuthorLogic.canStartPurchase(purchaseState)
    }

    /// Загружает три товара из App Store. Повторный вызов, пока идёт загрузка,
    /// игнорируется; после ошибки/пустого списка — обычный повтор.
    func loadProducts() async {
        guard loadState != .loading else { return }
        #if canImport(StoreKit)
        startTransactionUpdatesIfNeeded()
        loadState = .loading
        do {
            let loaded = try await Product.products(for: SupportAuthorCatalog.productIDs)
            let mapped = loaded.map {
                SupportProduct(id: $0.id, title: $0.displayName, displayPrice: $0.displayPrice)
            }
            switch SupportAuthorLogic.loadState(for: mapped) {
            case .loaded:
                let ordered = SupportAuthorLogic.orderedProducts(mapped)
                storeKitProducts = Dictionary(
                    loaded.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                products = ordered
                loadState = .loaded
            case .empty:
                storeKitProducts = [:]
                products = []
                loadState = .empty
            case .failed(let message):
                storeKitProducts = [:]
                products = []
                loadState = .failed(message)
            case .idle, .loading:
                break
            }
        } catch {
            storeKitProducts = [:]
            products = []
            loadState = .failed(SupportAuthorLogic.loadErrorMessage(for: error))
        }
        #else
        products = []
        loadState = .failed(SupportAuthorLogic.unavailableMessage)
        #endif
    }

    /// То же, что `loadProducts()`: удобно для кнопки «Повторить».
    func retryLoad() async {
        await loadProducts()
    }

    /// Запускает покупку выбранного товара. Пока предыдущая покупка идёт или
    /// ждёт подтверждения, повторный вызов ничего не делает. Отмена
    /// StoreKit (`.userCancelled`) тихо возвращает `.idle`; `.pending` ставит
    /// `.pending(productID:)` без повторной покупки; ошибка — `.failed(текст)`.
    func purchase(productID: String) async {
        guard SupportAuthorLogic.canStartPurchase(purchaseState) else { return }
        #if canImport(StoreKit)
        guard let product = storeKitProducts[productID] else {
            purchaseState = .failed(SupportAuthorLogic.purchaseUnavailableMessage)
            return
        }
        purchaseState = .purchasing(productID: productID)
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    apply(.success(productID: transaction.productID))
                case .unverified:
                    apply(.failed(message: SupportAuthorLogic.unverifiedMessage))
                }
            case .userCancelled:
                apply(.cancelled)
            case .pending:
                apply(.pending(productID: productID))
            @unknown default:
                apply(.failed(message: SupportAuthorLogic.unknownResultMessage))
            }
        } catch is CancellationError {
            apply(.cancelled)
        } catch {
            apply(.failed(message: SupportAuthorLogic.purchaseErrorMessage(for: error)))
        }
        #else
        purchaseState = .failed(SupportAuthorLogic.unavailableMessage)
        #endif
    }

    /// Сбрасывает успех/ошибку в выбор; активную покупку и ожидание
    /// подтверждения не сбрасывает, чтобы не создать вторую покупку.
    func resetPurchaseState() {
        purchaseState = SupportAuthorLogic.resetPurchaseState(purchaseState)
    }

    private func apply(_ outcome: SupportPurchaseOutcome) {
        if case .cancelled = outcome {
            // Отмена не должна затирать уже пришедший успех/ожидание.
            if case .purchasing = purchaseState {
                purchaseState = SupportAuthorLogic.state(after: outcome)
            }
            return
        }
        purchaseState = SupportAuthorLogic.state(after: outcome)
    }

    #if canImport(StoreKit)
    /// Слушает обновления транзакций: покупка, ожидавшая подтверждения
    /// (`.pending`), после одобрения приходит сюда; подтверждённую
    /// consumable-транзакцию обязательно завершаем (`finish()`).
    private func startTransactionUpdatesIfNeeded() {
        guard transactionUpdatesTask == nil else { return }
        transactionUpdatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                await self.handleTransactionUpdate(result)
            }
        }
    }

    private func handleTransactionUpdate(_ result: VerificationResult<Transaction>) async {
        guard case .verified(let transaction) = result else { return }
        guard SupportAuthorCatalog.productIDs.contains(transaction.productID) else { return }
        await transaction.finish()
        if case .pending(let productID) = purchaseState, productID == transaction.productID {
            purchaseState = .success(productID: transaction.productID)
        }
    }
    #endif
}
