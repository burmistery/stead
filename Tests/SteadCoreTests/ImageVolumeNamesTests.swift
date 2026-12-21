import XCTest
@testable import SteadCore

final class ImageVolumeNamesTests: XCTestCase {
    func testAutoNameMatchesGuestAgentRule() {
        // Те же значения проверяет guest/agent/imagevolumes_test.go: правило
        // хеша у iPhone и гостя должно совпадать.
        XCTAssertEqual(
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos:stable", target: "/var/opt/memos"),
            "memos-b1f11511"
        )
        XCTAssertEqual(
            ImageVolumeNames.autoName(imageReference: "registry.example/team/app:1", target: "/cache"),
            "app-bf2101a2"
        )
        XCTAssertEqual(
            ImageVolumeNames.autoName(imageReference: "registry.example/team/app:1", target: "/data"),
            "app-a32fd31a"
        )
        // Короткая ссылка и ссылка с latest — один и тот же образ.
        XCTAssertEqual(
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos", target: "/var/opt/memos"),
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos:latest", target: "/var/opt/memos")
        )
        // Разные образы / пути — разные имена.
        XCTAssertNotEqual(
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos", target: "/var/opt/memos"),
            ImageVolumeNames.autoName(imageReference: "neosmemo/other", target: "/var/opt/memos")
        )
        XCTAssertNotEqual(
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos", target: "/var/opt/memos"),
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos", target: "/data")
        )
        // Хвостовой слэш пути не меняет имя.
        XCTAssertEqual(
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos", target: "/var/opt/memos/"),
            ImageVolumeNames.autoName(imageReference: "neosmemo/memos", target: "/var/opt/memos")
        )
    }

    func testLegacyCandidatesCoverOldAgentNames() {
        XCTAssertEqual(ImageVolumeNames.legacyBaseName(imageReference: "filebrowser/filebrowser"), "filebrowser")
        let first = ImageVolumeNames.legacyCandidates(imageReference: "filebrowser/filebrowser", target: "/database")
        XCTAssertTrue(first.contains("filebrowser"))
        let second = ImageVolumeNames.legacyCandidates(imageReference: "filebrowser/filebrowser", target: "/config")
        XCTAssertTrue(second.contains("filebrowser"))
        // У второго пути есть своё имя с хешем; владельческий filebrowser-edfdc939
        // должен распознаваться как прежний автотом этого образа.
        let hashed = second.first { $0.hasPrefix("filebrowser-") }
        XCTAssertNotNil(hashed)
        XCTAssertEqual(ImageVolumeNames.legacyBaseName(imageReference: "ghcr.io/Some/App@sha256:abcdef"), "app")
    }

    func testMigratedMountsRenamesOnlyLegacyAutoVolumes() {
        let image = "filebrowser/filebrowser"
        let oldSecond = ImageVolumeNames.legacyCandidates(imageReference: image, target: "/config")
            .first { $0.hasPrefix("filebrowser-") }!
        let mounts = [
            ContainerMount(volumeName: "filebrowser", containerPath: "/database"),
            ContainerMount(volumeName: oldSecond, containerPath: "/config"),
            ContainerMount(volumeName: "stead-vol-user", containerPath: "/user"),
            ContainerMount(volumeName: "image-01234567", containerPath: "/already")
        ]
        let migrated = ImageVolumeNames.migratedMounts(mounts, imageReference: image)
        XCTAssertEqual(migrated.renames.count, 2)
        XCTAssertEqual(
            migrated.mounts[0].volumeName,
            ImageVolumeNames.autoName(imageReference: image, target: "/database")
        )
        XCTAssertEqual(
            migrated.mounts[1].volumeName,
            ImageVolumeNames.autoName(imageReference: image, target: "/config")
        )
        XCTAssertEqual(migrated.mounts[2].volumeName, "stead-vol-user")
        XCTAssertEqual(migrated.mounts[3].volumeName, "image-01234567")
        // Прежний формат буквального префикса `image-XXXXXXXX` тоже переносится.
        let literal = ImageVolumeNames.autoName(imageReference: "neosmemo/memos:stable", target: "/var/opt/memos")
            .replacingOccurrences(of: "memos-", with: "image-")
        let legacyLiteral = [ContainerMount(volumeName: literal, containerPath: "/var/opt/memos")]
        let migratedLiteral = ImageVolumeNames.migratedMounts(legacyLiteral, imageReference: "neosmemo/memos:stable")
        XCTAssertEqual(migratedLiteral.renames.count, 1)
        XCTAssertEqual(migratedLiteral.renames[0].from, literal)
        XCTAssertEqual(migratedLiteral.mounts[0].volumeName, "memos-b1f11511")
    }
}
