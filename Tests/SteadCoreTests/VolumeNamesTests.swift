import XCTest
@testable import SteadCore
import DockerAPIKit

final class VolumeNamesTests: XCTestCase {
    func testDisplayNameAcceptsAnyNonEmptyUnicodeName() {
        XCTAssertEqual(VolumeNames.normalizedDisplayName("  Мои данные  "), "Мои данные")
        XCTAssertEqual(VolumeNames.normalizedDisplayName("WEB_DATA"), "WEB_DATA")
        XCTAssertEqual(VolumeNames.normalizedDisplayName("тест 1.2 (копия)"), "тест 1.2 (копия)")
        XCTAssertEqual(VolumeNames.normalizedDisplayName("данные 🚀"), "данные 🚀")
        XCTAssertNil(VolumeNames.normalizedDisplayName("   "))
        XCTAssertNotNil(VolumeNames.displayNameError(""))
        XCTAssertEqual(
            VolumeNames.displayNameError(String(repeating: "я", count: 81)),
            "Имя тома не длиннее 80 символов"
        )
        XCTAssertNil(VolumeNames.displayNameError(String(repeating: "я", count: 80)))
    }

    func testInternalNameIsValidASCIIAndUnique() {
        let first = VolumeNames.newInternalName(existing: [], id: "ABC-123-def")
        XCTAssertEqual(first, "stead-vol-abc123def")
        XCTAssertTrue(first.hasPrefix("stead-vol-"))
        XCTAssertTrue(VolumeNames.isValidInternalName(first))
        XCTAssertTrue(first.unicodeScalars.allSatisfy { $0.value < 128 })

        let second = VolumeNames.newInternalName(
            existing: ["stead-vol-abc123def"],
            id: "ABC-123-def"
        )
        XCTAssertEqual(second, "stead-vol-abc123def-2")
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(VolumeNames.isValidInternalName(second))

        // Кириллица в id не попадает во внутреннее имя.
        let fallback = VolumeNames.newInternalName(existing: [], id: "привет")
        XCTAssertEqual(fallback, "stead-vol-volume")
        XCTAssertTrue(VolumeNames.isValidInternalName(fallback))
    }

    func testDisplayNameUsesLabelThenMapThenInternalName() {
        let labeled = DockerVolume(
            name: "stead-vol-aaa",
            labels: ["stead.name": "Мои данные", "app": "web"]
        )
        XCTAssertEqual(VolumeNames.displayName(for: labeled), "Мои данные")
        XCTAssertEqual(VolumeNames.displayName(for: labeled, map: ["stead-vol-aaa": "Из карты"]), "Мои данные")

        let unlabeled = DockerVolume(name: "stead-vol-bbb")
        XCTAssertEqual(VolumeNames.displayName(for: unlabeled, map: ["stead-vol-bbb": "WEB_DATA"]), "WEB_DATA")
        XCTAssertEqual(VolumeNames.displayName(for: unlabeled), "stead-vol-bbb")

        let legacy = DockerVolume(name: "old_data")
        XCTAssertEqual(
            VolumeNames.displayName(
                forDockerName: "old_data",
                volumes: [labeled, legacy],
                map: ["stead-vol-aaa": "Мои данные"]
            ),
            "old_data"
        )
        XCTAssertEqual(
            VolumeNames.displayName(
                forDockerName: "stead-vol-aaa",
                volumes: [labeled],
                map: [:]
            ),
            "Мои данные"
        )
    }

    func testInternalNameResolvesDisplayAndLegacyNames() {
        let a = DockerVolume(name: "stead-vol-aaa", labels: ["stead.name": "Мои данные"])
        let b = DockerVolume(name: "stead-vol-bbb", labels: ["stead.name": "Мои данные"])
        let legacy = DockerVolume(name: "old_data")
        let volumes = [a, b, legacy]
        let map = ["stead-vol-ccc": "тест 1.2 (копия)"]

        XCTAssertEqual(VolumeNames.internalName(forDisplayName: "Мои данные", volumes: volumes), "stead-vol-aaa")
        XCTAssertEqual(VolumeNames.internalName(forDisplayName: "  Мои данные ", volumes: volumes), "stead-vol-aaa")
        XCTAssertEqual(VolumeNames.internalName(forDisplayName: "stead-vol-bbb", volumes: volumes), "stead-vol-bbb")
        XCTAssertEqual(VolumeNames.internalName(forDisplayName: "old_data", volumes: volumes), "old_data")
        XCTAssertEqual(VolumeNames.internalName(forDisplayName: "тест 1.2 (копия)", volumes: volumes, map: map), "stead-vol-ccc")
        XCTAssertEqual(VolumeNames.internalName(forDisplayName: "неизвестный том", volumes: volumes), nil)
        XCTAssertEqual(VolumeNames.internalName(forDisplayName: "   ", volumes: volumes), nil)
    }

    func testLabelsWithDisplayNameKeepOtherLabels() {
        let labels = VolumeNames.labels(
            addingDisplayName: "Мои данные",
            to: ["tier": "db", "stead.name": "старое"]
        )
        XCTAssertEqual(labels["tier"], "db")
        XCTAssertEqual(labels["stead.name"], "Мои данные")
    }
}
