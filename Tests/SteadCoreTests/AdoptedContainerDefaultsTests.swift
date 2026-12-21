import XCTest
@testable import SteadCore

final class AdoptedContainerDefaultsTests: XCTestCase {
    private let imageEnvironment = [
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "NGINX_VERSION=1.29.3",
        "NJS_VERSION=0.9.5",
        "PKG_RELEASE=1~bookworm",
    ]
    private let imageCommand = ["nginx", "-g", "daemon off;"]

    func testAdoptWithoutUserOverridesLeavesEnvironmentAndCommandEmpty() {
        // Docker inspect контейнера на образе nginx: Env уже содержит PATH и
        // версии образа, плюс HOSTNAME от движка; Cmd совпадает с Cmd образа.
        let containerEnvironment = imageEnvironment + ["HOSTNAME=1e70b7e3e1b4"]
        let containerCommand = imageCommand

        let environment = AdoptedContainerDefaults.filteredEnvironment(
            containerEnvironment,
            imageEnvironment: imageEnvironment
        )
        let command = AdoptedContainerDefaults.command(
            containerCommand,
            imageCommand: imageCommand
        )

        XCTAssertEqual(environment, [])
        XCTAssertEqual(command, [])
    }

    func testAdoptKeepsOnlyUserEnvironmentAndCommandOverrides() {
        let userCommand = ["nginx", "-g", "daemon off;", "-c", "/x"]
        let containerEnvironment = imageEnvironment + ["HOSTNAME=1e70b7e3e1b4", "FOO=bar"]

        let environment = AdoptedContainerDefaults.filteredEnvironment(
            containerEnvironment,
            imageEnvironment: imageEnvironment
        )
        let command = AdoptedContainerDefaults.command(
            userCommand,
            imageCommand: imageCommand
        )

        XCTAssertEqual(environment, ["FOO=bar"])
        XCTAssertEqual(command, userCommand)
    }

    func testAdoptKeepsUserOverrideOfImageVariableAndDropsHostname() {
        let imageEnv = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/bin", "NGINX_VERSION=1.29.3"]
        let containerEnv = [
            "PATH=/custom/bin",
            "NGINX_VERSION=1.29.3",
            "HOSTNAME=web-1",
            "TZ=Europe/Moscow",
        ]

        let filtered = AdoptedContainerDefaults.filteredEnvironment(
            containerEnv,
            imageEnvironment: imageEnv
        )
        XCTAssertEqual(filtered, ["PATH=/custom/bin", "TZ=Europe/Moscow"])
    }

    func testAdoptKeepsOnlyUserLabels() {
        let imageLabels = [
            "org.opencontainers.image.title": "nginx",
            "org.opencontainers.image.version": "1.29.3",
        ]
        let containerLabels = imageLabels.merging([
            "stead.scheme": "https",
            "com.example.team": "ops",
        ]) { _, new in new }

        let filtered = AdoptedContainerDefaults.labels(
            containerLabels,
            imageLabels: imageLabels
        )

        XCTAssertEqual(filtered, ["stead.scheme": "https", "com.example.team": "ops"])
    }

    func testCommandFromImageOrEmptyStaysEmpty() {
        XCTAssertEqual(
            AdoptedContainerDefaults.command([], imageCommand: imageCommand),
            []
        )
        XCTAssertEqual(
            AdoptedContainerDefaults.command(["sh"], imageCommand: imageCommand),
            ["sh"]
        )
        XCTAssertEqual(
            AdoptedContainerDefaults.command([], imageCommand: []),
            []
        )
    }
}
