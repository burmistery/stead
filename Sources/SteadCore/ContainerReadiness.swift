import Foundation
import DockerAPIKit
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Состояние готовности контейнера: можно ли уже заходить на его адрес.
public enum ContainerReadinessState: String, Equatable, Sendable, Codable {
    /// Контейнер не запущен.
    case stopped
    /// Контейнер запущен, но приложение ещё не принимает соединения или
    /// healthcheck ещё выполняется.
    case starting
    /// Порт отвечает (или healthcheck пройден) — можно открывать адрес.
    case ready
    /// Контейнер не отвечает на порту после ожидания или healthcheck
    /// перешёл в `unhealthy`.
    case unhealthy
    /// Определить готовность нечем: нет опубликованных TCP-портов и
    /// healthcheck не настроен.
    case unknown
}

/// Готовность контейнера для показа в списке приложений и для решения
/// «можно ли уже открывать адрес».
public struct ContainerReadiness: Equatable, Sendable {
    public var state: ContainerReadinessState
    public var detail: String
    /// Проверенный опубликованный TCP-порт на устройстве (если есть).
    public var port: Int?
    public var checkedAt: Date?

    public init(
        state: ContainerReadinessState,
        detail: String = "",
        port: Int? = nil,
        checkedAt: Date? = nil
    ) {
        self.state = state
        self.detail = detail
        self.port = port
        self.checkedAt = checkedAt
    }

    public var isReady: Bool { state == .ready }

    /// Короткая подпись для строки приложения; UI может локализовать/заменить.
    public var title: String {
        switch state {
        case .stopped: return "остановлен"
        case .starting: return "запускается"
        case .ready: return port.map { "адрес отвечает (порт \($0))" } ?? "готов"
        case .unhealthy: return port.map { "порт \($0) не отвечает" } ?? "не отвечает"
        case .unknown: return "запущен"
        }
    }
}

/// Параметры оценки готовности без обращения к сети (чистая функция для
/// тестов и для состояний, где проба не нужна).
public struct ContainerReadinessInput: Equatable, Sendable {
    public var running: Bool
    public var healthStatus: String?
    public var primaryPort: Int?
    public var primaryReachable: Bool
    public var runningSince: Date?
    public var now: Date
    public var portTimeout: TimeInterval

    public init(
        running: Bool,
        healthStatus: String? = nil,
        primaryPort: Int? = nil,
        primaryReachable: Bool = false,
        runningSince: Date? = nil,
        now: Date = Date(),
        portTimeout: TimeInterval = ContainerReadinessPolicy.portProbeTimeout
    ) {
        self.running = running
        self.healthStatus = healthStatus
        self.primaryPort = primaryPort
        self.primaryReachable = primaryReachable
        self.runningSince = runningSince
        self.now = now
        self.portTimeout = portTimeout
    }
}

public enum ContainerReadinessPolicy {
    /// Сколько ждать ответа порта после запуска контейнера, прежде чем
    /// показать «не отвечает» (проба продолжает выполняться и после этого).
    public static let portProbeTimeout: TimeInterval = 60

    /// Те же веб-порты, что использует кнопка «Открыть в браузере».
    public static let webPorts: Set<Int> = [
        80, 443, 3000, 3001, 5000, 8000, 8080, 8443, 9000, 8090, 2368,
    ]

    /// Главный опубликованный TCP-порт контейнера: первый веб-порт, иначе
    /// первый опубликованный TCP-порт. Служебные порты исключаются.
    public static func primaryPublishedTCPPort(
        ports: [DockerPort],
        excluding: Set<Int> = []
    ) -> Int? {
        let published = ports
            .filter { $0.type.lowercased() == "tcp" }
            .compactMap(\.publicPort)
            .filter { !excluding.contains($0) }
        if let web = published.first(where: { webPorts.contains($0) }) {
            return web
        }
        return published.first
    }

    /// Статус healthcheck из строки `Status` Docker (`Up (healthy)`,
    /// `Up 5 seconds (health: starting)` и т.п.).
    public static func healthStatus(fromDockerStatus status: String) -> String? {
        let lower = status.lowercased()
        if lower.contains("(unhealthy)") { return "unhealthy" }
        if lower.contains("(healthy)") { return "healthy" }
        if lower.contains("(starting)") || lower.contains("(health: starting)") {
            return "starting"
        }
        return nil
    }

    public static func evaluate(_ input: ContainerReadinessInput) -> ContainerReadiness {
        if !input.running {
            return ContainerReadiness(state: .stopped, detail: "приложение остановлено", checkedAt: input.now)
        }
        // Без опубликованных TCP-портов готовность определять нечем:
        // приложение запущено и доступно через терминал.
        guard let port = input.primaryPort else {
            return ContainerReadiness(
                state: .unknown,
                detail: "нет опубликованных TCP-портов",
                checkedAt: input.now
            )
        }
        // Живой ответ порта важнее healthcheck: при `starting` проверка порта
        // идёт параллельно, а поздний ответ после таймаута снова даёт `.ready`.
        if input.primaryReachable {
            return ContainerReadiness(
                state: .ready,
                detail: "порт \(port) отвечает",
                port: port,
                checkedAt: input.now
            )
        }
        let health = input.healthStatus?.lowercased()
        if health == "healthy" {
            return ContainerReadiness(
                state: .ready,
                detail: "проверка состояния пройдена",
                port: port,
                checkedAt: input.now
            )
        }
        if health == "unhealthy" {
            return ContainerReadiness(
                state: .unhealthy,
                detail: "проверка состояния не проходит",
                port: port,
                checkedAt: input.now
            )
        }
        if let since = input.runningSince,
           input.now.timeIntervalSince(since) >= input.portTimeout {
            return ContainerReadiness(
                state: .unhealthy,
                detail: "порт \(port) не отвечает",
                port: port,
                checkedAt: input.now
            )
        }
        if health == "starting" {
            return ContainerReadiness(
                state: .starting,
                detail: "проверка состояния выполняется",
                port: port,
                checkedAt: input.now
            )
        }
        return ContainerReadiness(
            state: .starting,
            detail: "жду ответа на порту \(port)",
            port: port,
            checkedAt: input.now
        )
    }
}

/// Проверка TCP-порта на loopback-адресе телефона (куда QEMU пробрасывает
/// опубликованный порт контейнера). Работает и на iOS, и на Linux (тесты).
public enum TCPPortProbe {
    public static func isReachable(
        host: String = "127.0.0.1",
        port: Int,
        timeout: TimeInterval = 0.4
    ) -> Bool {
        guard port > 0, port <= 65535 else { return false }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        hints.ai_protocol = Int32(IPPROTO_TCP)
        var result: UnsafeMutablePointer<addrinfo>?
        let portText = String(port)
        let rc = host.withCString { hostPtr in
            portText.withCString { portPtr in
                getaddrinfo(hostPtr, portPtr, &hints, &result)
            }
        }
        guard rc == 0, let first = result else { return false }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        let deadline = Date().addingTimeInterval(timeout)
        while let info = cursor {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let connected = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if connected == 0 {
                    close(fd)
                    return true
                }
                if errno == EINPROGRESS {
                    if waitWritable(fd: fd, deadline: deadline) {
                        var soError: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        let opt = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
                        close(fd)
                        if opt == 0 && soError == 0 { return true }
                        cursor = info.pointee.ai_next
                        continue
                    }
                }
                close(fd)
            }
            cursor = info.pointee.ai_next
        }
        return false
    }

    private static func waitWritable(fd: Int32, deadline: Date) -> Bool {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            var descriptor = pollfd(
                fd: fd,
                events: Int16(POLLOUT),
                revents: 0
            )
            let milliseconds = Int32(max(1, min(remaining * 1000, 500)))
            let ready = poll(&descriptor, 1, milliseconds)
            if ready > 0 {
                return (descriptor.revents & Int16(POLLOUT)) != 0
            }
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 { return false }
        }
    }
}
