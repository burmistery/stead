import XCTest
@testable import SteadCore

final class RegistryAccountsTests: XCTestCase {
    func testDockerHubAccountUsesCatalogName() {
        let hub = RegistryAccount(
            host: "registry-1.docker.io",
            login: "user",
            maskedToken: "••••1234",
            isDockerHub: true,
            allowInsecure: false
        )
        XCTAssertEqual(hub.displayHost, "Каталог образов")
        XCTAssertEqual(hub.signInTitle, "Войти в каталог образов")
        XCTAssertEqual(hub.host, "registry-1.docker.io")

        let other = RegistryAccount(
            host: "ghcr.io",
            login: "user",
            maskedToken: "••••1234",
            isDockerHub: false,
            allowInsecure: false
        )
        XCTAssertEqual(other.displayHost, "ghcr.io")
        XCTAssertEqual(other.signInTitle, "Войти в реестр")
    }
}
