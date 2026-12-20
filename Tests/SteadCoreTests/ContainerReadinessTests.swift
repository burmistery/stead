import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import SteadCore
import DockerAPIKit

final class ContainerReadinessTests: XCTestCase {
    func testHealthStatusParsing() {
        XCTAssertEqual(ContainerReadinessPolicy.healthStatus(fromDockerStatus: "Up 5 seconds (healthy)"), "healthy")
        XCTAssertEqual(ContainerReadinessPolicy.healthStatus(fromDockerStatus: "Up (unhealthy)"), "unhealthy")
        XCTAssertEqual(ContainerReadinessPolicy.healthStatus(fromDockerStatus: "Up (health: starting)"), "starting")
        XCTAssertEqual(ContainerReadinessPolicy.healthStatus(fromDockerStatus: "Up (starting)"), "starting")
        XCTAssertNil(ContainerReadinessPolicy.healthStatus(fromDockerStatus: "Up 10 seconds"))
    }

    func testPrimaryPortChoosesWebPortAndSkipsReserved() {
        let ports = [
            DockerPort(privatePort: 9090, publicPort: 9090, type: "tcp"),
            DockerPort(privatePort: 80, publicPort: 8080, type: "tcp"),
            DockerPort(privatePort: 22, publicPort: 2222, type: "tcp"),
        ]
        XCTAssertEqual(ContainerReadinessPolicy.primaryPublishedTCPPort(ports: ports), 8080)
        XCTAssertEqual(
            ContainerReadinessPolicy.primaryPublishedTCPPort(
                ports: [DockerPort(privatePort: 80, publicPort: 8080, type: "tcp")],
                excluding: [8080]
            ),
            nil
        )
        XCTAssertEqual(
            ContainerReadinessPolicy.primaryPublishedTCPPort(
                ports: [
                    DockerPort(privatePort: 7000, publicPort: 7000, type: "tcp"),
                    DockerPort(privatePort: 7001, publicPort: 7001, type: "udp"),
                ]
            ),
            7000
        )
    }

    func testEvaluateStates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let started = now.addingTimeInterval(-5)

        let stopped = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(running: false, primaryPort: 8080, now: now)
        )
        XCTAssertEqual(stopped.state, .stopped)

        let healthy = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(running: true, healthStatus: "healthy", now: now)
        )
        XCTAssertEqual(healthy.state, .ready)

        let unhealthyHealth = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(running: true, healthStatus: "unhealthy", now: now)
        )
        XCTAssertEqual(unhealthyHealth.state, .unhealthy)

        let healthStarting = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(running: true, healthStatus: "starting", now: now)
        )
        XCTAssertEqual(healthStarting.state, .starting)

        let noPorts = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(running: true, now: now)
        )
        XCTAssertEqual(noPorts.state, .unknown)

        let ready = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(
                running: true, primaryPort: 8080, primaryReachable: true,
                runningSince: started, now: now, portTimeout: 60
            )
        )
        XCTAssertEqual(ready.state, .ready)
        XCTAssertEqual(ready.port, 8080)

        let waiting = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(
                running: true, primaryPort: 8080, primaryReachable: false,
                runningSince: started, now: now, portTimeout: 60
            )
        )
        XCTAssertEqual(waiting.state, .starting)

        let timedOut = ContainerReadinessPolicy.evaluate(
            ContainerReadinessInput(
                running: true, primaryPort: 8080, primaryReachable: false,
                runningSince: started, now: now, portTimeout: 3
            )
        )
        XCTAssertEqual(timedOut.state, .unhealthy)
        XCTAssertEqual(timedOut.port, 8080)
    }

    func testTCPProbeAgainstListeningAndClosedPort() throws {
        let listener = try LocalTCPListener()
        XCTAssertTrue(TCPPortProbe.isReachable(port: Int(listener.port), timeout: 1.0))
        listener.shutdown()
        XCTAssertFalse(TCPPortProbe.isReachable(port: Int(listener.port), timeout: 0.3))
    }
}

/// Простейший TCP-слушатель на 127.0.0.1:0 для проверки пробы порта.
private final class LocalTCPListener {
    private var fd: Int32
    let port: UInt16

    init() throws {
        #if canImport(Darwin)
        let streamType = SOCK_STREAM
        #else
        let streamType = Int32(SOCK_STREAM.rawValue)
        #endif
        let socketFD = socket(AF_INET, streamType, 0)
        fd = socketFD
        guard socketFD >= 0 else { throw NSError(domain: "LocalTCPListener", code: 1) }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            _ = close(socketFD)
            throw NSError(domain: "LocalTCPListener", code: 2)
        }
        guard listen(socketFD, 1) == 0 else {
            _ = close(socketFD)
            throw NSError(domain: "LocalTCPListener", code: 3)
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(socketFD, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else {
            _ = close(socketFD)
            throw NSError(domain: "LocalTCPListener", code: 4)
        }
        port = UInt16(bigEndian: bound.sin_port)
    }

    func shutdown() {
        if fd >= 0 {
            _ = close(fd)
            fd = -1
        }
    }

    deinit { shutdown() }
}
