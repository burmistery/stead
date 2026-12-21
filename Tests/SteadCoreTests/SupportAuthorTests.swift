import XCTest
@testable import SteadCore

final class SupportAuthorTests: XCTestCase {
    private func product(_ id: String, title: String = "", price: String = "100 ₽") -> SupportProduct {
        SupportProduct(id: id, title: title, displayPrice: price)
    }

    func testCatalogOrderIsFixed() {
        XCTAssertEqual(
            SupportAuthorCatalog.productIDs,
            [
                "dev.stead.app.support.small",
                "dev.stead.app.support.medium",
                "dev.stead.app.support.large"
            ]
        )
    }

    func testOrderedProductsUsesCatalogOrderDropsUnknownAndDuplicates() {
        let input = [
            product("dev.stead.app.support.large", title: "Большая"),
            product("other.product", title: "Чужая"),
            product("dev.stead.app.support.small", title: "Небольшая", price: "100 ₽"),
            product("dev.stead.app.support.medium", title: "Средняя", price: "500 ₽"),
            product("dev.stead.app.support.small", title: "Дубль", price: "999 ₽")
        ]
        let ordered = SupportAuthorLogic.orderedProducts(input)
        XCTAssertEqual(
            ordered.map(\.id),
            [
                "dev.stead.app.support.small",
                "dev.stead.app.support.medium",
                "dev.stead.app.support.large"
            ]
        )
        XCTAssertEqual(ordered.first?.title, "Небольшая")
        XCTAssertEqual(ordered.first?.displayPrice, "100 ₽")
    }

    func testLoadStateEmptyPartialAndLoaded() {
        XCTAssertEqual(SupportAuthorLogic.loadState(for: []), .empty)
        XCTAssertEqual(SupportAuthorLogic.loadState(for: [product("other.product")]), .empty)

        let partial = SupportAuthorLogic.loadState(for: [product(SupportAuthorCatalog.smallProductID)])
        XCTAssertEqual(partial, .failed(SupportAuthorLogic.partialLoadMessage))
        XCTAssertFalse(SupportAuthorLogic.partialLoadMessage.isEmpty)

        let full = SupportAuthorCatalog.productIDs.map { product($0) }
        XCTAssertEqual(SupportAuthorLogic.loadState(for: full), .loaded)
    }

    func testPurchaseOutcomeTransitions() {
        XCTAssertEqual(
            SupportAuthorLogic.state(after: .success(productID: SupportAuthorCatalog.mediumProductID)),
            .success(productID: SupportAuthorCatalog.mediumProductID)
        )
        XCTAssertEqual(SupportAuthorLogic.state(after: .cancelled), .idle)
        XCTAssertEqual(
            SupportAuthorLogic.state(after: .pending(productID: SupportAuthorCatalog.largeProductID)),
            .pending(productID: SupportAuthorCatalog.largeProductID)
        )
        XCTAssertEqual(
            SupportAuthorLogic.state(after: .failed(message: "Нет сети")),
            .failed("Нет сети")
        )
    }

    func testOnlyOnePurchaseAtATimeAndPendingBlocksRetry() {
        XCTAssertTrue(SupportAuthorLogic.canStartPurchase(.idle))
        XCTAssertFalse(
            SupportAuthorLogic.canStartPurchase(.purchasing(productID: SupportAuthorCatalog.smallProductID))
        )
        XCTAssertFalse(
            SupportAuthorLogic.canStartPurchase(.pending(productID: SupportAuthorCatalog.smallProductID))
        )
        XCTAssertTrue(
            SupportAuthorLogic.canStartPurchase(.success(productID: SupportAuthorCatalog.smallProductID))
        )
        XCTAssertTrue(SupportAuthorLogic.canStartPurchase(.failed("Ошибка")))
    }

    func testResetKeepsInFlightAndClearsTerminalState() {
        let purchasing = SupportPurchaseState.purchasing(productID: SupportAuthorCatalog.smallProductID)
        let pending = SupportPurchaseState.pending(productID: SupportAuthorCatalog.smallProductID)
        XCTAssertEqual(SupportAuthorLogic.resetPurchaseState(purchasing), purchasing)
        XCTAssertEqual(SupportAuthorLogic.resetPurchaseState(pending), pending)
        XCTAssertEqual(
            SupportAuthorLogic.resetPurchaseState(.success(productID: SupportAuthorCatalog.smallProductID)),
            .idle
        )
        XCTAssertEqual(SupportAuthorLogic.resetPurchaseState(.failed("Ошибка")), .idle)
        XCTAssertEqual(SupportAuthorLogic.resetPurchaseState(.idle), .idle)
    }

    func testErrorMessagesIncludeReasonAndFallback() {
        let error = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Нет сети"])
        let load = SupportAuthorLogic.loadErrorMessage(for: error)
        XCTAssertTrue(load.hasPrefix("Не удалось загрузить варианты поддержки"))
        XCTAssertTrue(load.contains("Нет сети"))

        let purchase = SupportAuthorLogic.purchaseErrorMessage(for: error)
        XCTAssertTrue(purchase.hasPrefix("Не удалось выполнить покупку"))
        XCTAssertTrue(purchase.contains("Нет сети"))

        let empty = NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: ""])
        XCTAssertEqual(
            SupportAuthorLogic.loadErrorMessage(for: empty),
            "Не удалось загрузить варианты поддержки. Попробуйте ещё раз."
        )
        XCTAssertFalse(SupportAuthorLogic.emptyLoadMessage.isEmpty)
        XCTAssertFalse(SupportAuthorLogic.purchaseUnavailableMessage.isEmpty)
        XCTAssertFalse(SupportAuthorLogic.unavailableMessage.isEmpty)
    }
}
