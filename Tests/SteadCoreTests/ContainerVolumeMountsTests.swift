import XCTest
@testable import SteadCore
import DockerAPIKit

final class ContainerVolumeMountsTests: XCTestCase {
    /// Имя анонимного тома Docker — 64 шестнадцатеричных символа.
    private let anonymous = String(repeating: "0123456789abcdef", count: 4)

    /// Собираем `MountInfo` из того же JSON, который отдаёт Docker inspect
    /// (`/containers/{id}/json`, поле `Mounts`), чтобы тест проверял и декод.
    private func mountInfo(
        type: String = "volume",
        name: String? = nil,
        source: String? = nil,
        destination: String,
        rw: Bool? = true,
        mode: String? = "rw"
    ) -> DockerContainerInspect.MountInfo {
        var json: [String: Any] = [
            "Type": type,
            "Source": source ?? "/var/lib/docker/volumes/\(name ?? "none")/_data",
            "Destination": destination
        ]
        if let name { json["Name"] = name }
        if let rw { json["RW"] = rw }
        if let mode { json["Mode"] = mode }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(DockerContainerInspect.MountInfo.self, from: data)
    }

    func testMountsMappingVolumeNameDestinationAndReadOnly() {
        let infos = [
            mountInfo(name: anonymous, destination: "/var/opt/memos", rw: true, mode: "rw"),
            mountInfo(name: "memos-data", destination: "/data", rw: false, mode: "ro"),
            mountInfo(name: "shared", destination: "/shared", rw: true, mode: "rw,z"),
            mountInfo(type: "bind", name: nil, source: "/host/etc", destination: "/mnt/etc", rw: true, mode: "rw"),
            mountInfo(name: "no-destination", destination: "  ")
        ]

        let mounts = ContainerVolumeMounts.mounts(from: infos)

        XCTAssertEqual(mounts, [
            ContainerMount(volumeName: anonymous, containerPath: "/var/opt/memos", readOnly: false),
            ContainerMount(volumeName: "memos-data", containerPath: "/data", readOnly: true),
            ContainerMount(volumeName: "shared", containerPath: "/shared", readOnly: false),
            ContainerMount(volumeName: "/host/etc", containerPath: "/mnt/etc", readOnly: false)
        ])
    }

    func testNamedVolumeMountsExcludeBindAndUnnamedVolumes() {
        let infos = [
            mountInfo(name: anonymous, destination: "/var/opt/memos"),
            mountInfo(name: "memos-data", destination: "/data", rw: false, mode: "ro"),
            mountInfo(type: "bind", name: nil, source: "/host/etc", destination: "/mnt/etc"),
            mountInfo(type: "volume", name: "", destination: "/empty")
        ]

        let mounts = ContainerVolumeMounts.namedVolumeMounts(from: infos)

        XCTAssertEqual(mounts, [
            ContainerMount(volumeName: anonymous, containerPath: "/var/opt/memos", readOnly: false),
            ContainerMount(volumeName: "memos-data", containerPath: "/data", readOnly: true)
        ])
    }

    func testPreservingUnlistedAnonymousVolumeOnRecreate() {
        let infos = [
            mountInfo(name: anonymous, destination: "/var/opt/memos", rw: true, mode: "rw"),
            mountInfo(name: "user-volume", destination: "/data", rw: true, mode: "rw")
        ]

        // Форма редактирования пришла без тома memos (пользователь его не видел
        // в локальной записи) — анонимный том старого контейнера переносится,
        // именованный пользовательский остаётся как был в форме.
        let merged = ContainerVolumeMounts.preservingUnlistedAnonymousVolumes(
            existing: [],
            original: [],
            inspected: infos
        )

        XCTAssertEqual(merged, [
            ContainerMount(volumeName: anonymous, containerPath: "/var/opt/memos", readOnly: false)
        ])
    }

    func testPreservingRespectsExplicitlyRemovedAnonymousVolume() {
        let removed = ContainerMount(volumeName: anonymous, containerPath: "/var/opt/memos", readOnly: false)
        let infos = [mountInfo(name: anonymous, destination: "/var/opt/memos/")]

        let merged = ContainerVolumeMounts.preservingUnlistedAnonymousVolumes(
            existing: [],
            original: [removed],
            inspected: infos
        )

        XCTAssertTrue(merged.isEmpty, "том, убранный пользователем из формы, не должен возвращаться")
    }

    func testPreservingDoesNotOverrideExistingDestination() {
        let userMount = ContainerMount(volumeName: "my-data", containerPath: "/var/opt/memos")
        let infos = [mountInfo(name: anonymous, destination: "/var/opt/memos")]

        let merged = ContainerVolumeMounts.preservingUnlistedAnonymousVolumes(
            existing: [userMount],
            original: [],
            inspected: infos
        )

        XCTAssertEqual(merged, [userMount])
    }

    func testFillingMissingVolumeMountsAfterCreate() {
        let existing = [ContainerMount(volumeName: "data", containerPath: "/data", readOnly: false)]
        let infos = [
            mountInfo(name: anonymous, destination: "/var/opt/memos"),
            mountInfo(name: "data", destination: "/data/"),
            mountInfo(name: "other", destination: "/other", rw: false, mode: "ro"),
            mountInfo(type: "bind", name: nil, source: "/host", destination: "/mnt")
        ]

        let filled = ContainerVolumeMounts.fillingMissingVolumeMounts(existing: existing, inspected: infos)

        XCTAssertEqual(filled, [
            ContainerMount(volumeName: "data", containerPath: "/data", readOnly: false),
            ContainerMount(volumeName: anonymous, containerPath: "/var/opt/memos", readOnly: false),
            ContainerMount(volumeName: "other", containerPath: "/other", readOnly: true)
        ])
    }

    func testPreservingIgnoresNamedVolumes() {
        let infos = [mountInfo(name: "memos-data", destination: "/var/opt/memos")]

        let merged = ContainerVolumeMounts.preservingUnlistedAnonymousVolumes(
            existing: [],
            original: [],
            inspected: infos
        )

        XCTAssertTrue(merged.isEmpty, "именованные тома приходят из локальной записи, а не угадываются")
    }
}
