import XCTest
import DockerAPIKit
@testable import SteadCore

final class ContainerModelTests: XCTestCase {
    func testDecodeRejectsRecordWithoutV1Fields() {
        // Формат v1 строгий: запись без обязательных полей (старый формат с
        // одиночным портом) не декодируется, миграции нет.
        let json = """
        {"id":"old-id","name":"legacy","imageReference":"nginx:alpine","command":["nginx"],
         "arguments":[],"environment":[],"containerPort":80,"hostPort":8080,
         "state":"exited","createdAt":0}
        """
        XCTAssertThrowsError(try JSONDecoder().decode(LocalContainer.self, from: Data(json.utf8)))
    }

    func testRoundTripWithAllFields() throws {
        let original = LocalContainer(
            name: "web",
            imageReference: "nginx:alpine",
            command: ["nginx"],
            arguments: ["-g", "daemon off;"],
            environment: ["A=1"],
            shmSizeBytes: 128 << 20,
            mounts: [ContainerMount(volumeName: "data", containerPath: "/data", readOnly: true)],
            ports: [
                PortMapping(hostPort: 8080, containerPort: 80, protocol: "tcp"),
                PortMapping(hostPort: 8443, containerPort: 443, protocol: "tcp"),
            ],
            lanAccess: false,
            autoStart: true,
            restartPolicy: ContainerRestartPolicy(mode: .onFailure, maxRetries: 3),
            memoryLimitMB: 256,
            nanoCpus: 500_000_000,
            user: "1000:1000",
            privileged: true,
            labels: ["com.example.role": "web"],
            groupID: "group-1",
            logConfig: ContainerLogConfig(driver: "json-file", maxSize: "10m", maxFile: 3)
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(LocalContainer.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.ports.count, 2)
        XCTAssertEqual(decoded.logConfig.maxFile, 3)
    }

    func testOldRecordWithoutAutoStartDecodesFalse() throws {
        // Старый containers.json без поля autoStart читается с выключенным
        // автозапуском (обратная совместимость только для отсутствующего поля).
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"web","imageReference":"nginx:alpine",
         "command":[],"arguments":[],"environment":[],"state":"exited",
         "createdAt":0,"mounts":[],"ports":[],"lanAccess":false,
         "restartPolicy":{"mode":"no","maxRetries":0},"user":"","privileged":false,"labels":{},
         "logConfig":{"driver":"json-file"}}
        """
        let decoded = try JSONDecoder().decode(LocalContainer.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.name, "web")
        XCTAssertFalse(decoded.autoStart)
        let withTrue = json.replacingOccurrences(
            of: "\"lanAccess\":false,",
            with: "\"lanAccess\":false,\"autoStart\":true,"
        )
        let enabled = try JSONDecoder().decode(LocalContainer.self, from: Data(withTrue.utf8))
        XCTAssertTrue(enabled.autoStart)
        let encoded = String(decoding: try JSONEncoder().encode(enabled), as: UTF8.self)
        XCTAssertTrue(encoded.contains("autoStart"))
        let roundTrip = try JSONDecoder().decode(LocalContainer.self, from: try JSONEncoder().encode(enabled))
        XCTAssertTrue(roundTrip.autoStart)
    }

    func testNewContainerAutoStartDefaultsFalse() {
        let container = LocalContainer(name: "web", imageReference: "nginx:alpine")
        XCTAssertFalse(container.autoStart)
    }

    func testPortValidationRejectsBadPortsAndReserved() {
        let reserved: Set<Int> = [23750, 2375]
        XCTAssertNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 80, containerPort: 80)],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 23750, containerPort: 80)],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 2375, containerPort: 80)],
            reservedPorts: reserved,
            reservedDescription: "2375–2377, 23750–23752"
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [
                PortMapping(hostPort: 8080, containerPort: 80),
                PortMapping(hostPort: 8080, containerPort: 81),
            ],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 80, protocol: "sctp")],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 70000)],
            reservedPorts: reserved
        ))
    }

    func testUDPPortIsValidAndDoesNotClashWithTCP() {
        let reserved: Set<Int> = [2375, 23750]
        // UDP-порт допустим (кнопка TCP/UDP в форме), в т.ч. на служебных
        // номерах: служебные порты Stead — TCP, резерв идёт по номеру порта.
        XCTAssertNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 53, protocol: "udp")],
            reservedPorts: reserved
        ))
        XCTAssertNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 53, protocol: "UDP")],
            reservedPorts: reserved
        ))
        // Один и тот же порт устройства с разными протоколами — не дубль.
        XCTAssertNil(ContainerPortRules.validationError(
            ports: [
                PortMapping(hostPort: 8080, containerPort: 80, protocol: "tcp"),
                PortMapping(hostPort: 8080, containerPort: 53, protocol: "udp"),
            ],
            reservedPorts: reserved
        ))
        // Два одинаковых UDP-порта — ошибка.
        let duplicate = ContainerPortRules.validationError(
            ports: [
                PortMapping(hostPort: 8080, containerPort: 53, protocol: "udp"),
                PortMapping(hostPort: 8080, containerPort: 54, protocol: "udp"),
            ],
            reservedPorts: reserved
        )
        XCTAssertEqual(duplicate, "порт 8080/udp указан дважды")
        // Служебный порт Stead закрыт для обоих протоколов.
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 2375, containerPort: 53, protocol: "udp")],
            reservedPorts: reserved,
            reservedDescription: "2375–2377, 23750–23752"
        ))
    }

    func testPortConflictsBetweenContainers() {
        let messages = ContainerPortRules.conflicts(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            against: [
                (id: "a", name: "web", ports: [PortMapping(hostPort: 8080, containerPort: 80)]),
                (id: "b", name: "api", ports: [PortMapping(hostPort: 9090, containerPort: 90)]),
            ]
        )
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].contains("web"))
        XCTAssertTrue(messages[0].contains("8080"))
        let excluded = ContainerPortRules.conflicts(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            against: [(id: "a", name: "web", ports: [PortMapping(hostPort: 8080, containerPort: 80)])],
            excludingID: "a"
        )
        XCTAssertTrue(excluded.isEmpty)
        // UDP-порт у другого контейнера тому же TCP-порту не помеха, и наоборот.
        XCTAssertTrue(ContainerPortRules.conflicts(
            ports: [PortMapping(hostPort: 8080, containerPort: 53, protocol: "udp")],
            against: [(id: "a", name: "web", ports: [PortMapping(hostPort: 8080, containerPort: 80, protocol: "tcp")])]
        ).isEmpty)
        let udpMessages = ContainerPortRules.conflicts(
            ports: [PortMapping(hostPort: 5353, containerPort: 53, protocol: "udp")],
            against: [(id: "a", name: "dns", ports: [PortMapping(hostPort: 5353, containerPort: 53, protocol: "udp")])]
        )
        XCTAssertEqual(udpMessages.count, 1)
        XCTAssertTrue(udpMessages[0].contains("5353/udp"))
        XCTAssertTrue(udpMessages[0].contains("dns"))
    }

    func testStartConflictUsesRunningContainers() {
        let running = DockerContainer(
            id: "cid", names: ["/web"], image: "nginx", state: "running",
            ports: [DockerPort(privatePort: 80, publicPort: 8080, type: "tcp")]
        )
        let stopped = DockerContainer(
            id: "old", names: ["/old"], image: "nginx", state: "exited",
            ports: [DockerPort(privatePort: 80, publicPort: 9090, type: "tcp")]
        )
        let occupied = ContainerPortRules.occupiedHostPorts(containers: [running, stopped])
        XCTAssertEqual(occupied.count, 1)
        XCTAssertEqual(occupied[0].name, "web")
        let conflict = ContainerPortRules.startConflict(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            occupied: occupied
        )
        XCTAssertEqual(conflict, "порт 8080 уже занят приложением «web»")
        XCTAssertNil(ContainerPortRules.startConflict(
            ports: [PortMapping(hostPort: 9090, containerPort: 80)],
            occupied: occupied
        ))
        // Занятый TCP-порт не мешает UDP на том же номере.
        XCTAssertNil(ContainerPortRules.startConflict(
            ports: [PortMapping(hostPort: 8080, containerPort: 53, protocol: "udp")],
            occupied: occupied
        ))
        let udpRunning = DockerContainer(
            id: "dns", names: ["/dns"], image: "coredns", state: "running",
            ports: [DockerPort(privatePort: 53, publicPort: 5353, type: "udp")]
        )
        let udpOccupied = ContainerPortRules.occupiedHostPorts(containers: [udpRunning])
        XCTAssertEqual(udpOccupied.count, 1)
        XCTAssertEqual(udpOccupied[0].proto, "udp")
        let udpConflict = ContainerPortRules.startConflict(
            ports: [PortMapping(hostPort: 5353, containerPort: 53, protocol: "udp")],
            occupied: udpOccupied
        )
        XCTAssertEqual(udpConflict, "порт 5353/udp уже занят приложением «dns»")
        XCTAssertNil(ContainerPortRules.startConflict(
            ports: [PortMapping(hostPort: 5353, containerPort: 53, protocol: "tcp")],
            occupied: udpOccupied
        ))
    }

    func testPendingDeletesDecodesOldQueueAndKeepsNewFields() throws {
        let old = try JSONDecoder().decode(
            PendingDeletes.self,
            from: Data(#"{"containerIDs":["c1"],"imageReferences":["alpine"]}"#.utf8)
        )
        XCTAssertEqual(old.containerIDs, ["c1"])
        XCTAssertTrue(old.removeVolumes.isEmpty)
        XCTAssertTrue(old.renames.isEmpty)

        let pending = PendingDeletes(
            containerIDs: ["c1"],
            imageReferences: [],
            removeVolumes: ["c1"],
            renames: [PendingRename(containerID: "c2", name: "new-name")]
        )
        let decoded = try JSONDecoder().decode(PendingDeletes.self, from: JSONEncoder().encode(pending))
        XCTAssertEqual(decoded, pending)
        XCTAssertFalse(decoded.isEmpty)
        XCTAssertTrue(PendingDeletes().isEmpty)
    }
}
