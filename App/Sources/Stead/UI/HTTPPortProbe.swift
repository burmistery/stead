import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Проверка, что по адресу уже отвечает именно HTTP-служба приложения, а не
/// просто открыт TCP-порт или что-то ещё. QEMU hostfwd принимает соединение
/// сразу после старта контейнера, а гостевой прокси отвечает на TCP раньше,
/// чем сервис внутри успевает подняться, поэтому одной TCP-пробы мало.
///
/// Успехом считается только корректная строка ответа `HTTP/1.x NNN` со
/// статусом меньше 500: если сервер прислал TLS-предупреждение, мусор или
/// 502/503 (приложение ещё не готово), страница в браузере не откроется —
/// значит индикатор должен продолжать мигать зелёным, а не гореть.
enum HTTPPortProbe {
    static func isResponding(
        host: String = "127.0.0.1",
        port: Int,
        timeout: TimeInterval = 0.7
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
        let deadline = Date().addingTimeInterval(timeout)
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let connected = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                var isConnected = connected == 0
                if !isConnected && errno == EINPROGRESS {
                    if waitFor(fd: fd, event: Int16(POLLOUT), deadline: deadline) {
                        var soError: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        let opt = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
                        isConnected = opt == 0 && soError == 0
                    }
                }
                if isConnected && sendRequest(fd: fd, host: host, port: port, deadline: deadline) {
                    let response = readStatusLine(fd: fd, deadline: deadline)
                    close(fd)
                    if isUsableHTTPStatusLine(response) { return true }
                } else {
                    close(fd)
                }
            }
            cursor = info.pointee.ai_next
        }
        return false
    }

    /// Повторная проверка с паузой: первый кадр сервер может отдать ещё в
    /// процессе инициализации; сплошной зелёный — только когда страница
    /// отвечает стабильно.
    static func isStablyResponding(
        host: String = "127.0.0.1",
        port: Int,
        timeout: TimeInterval = 0.7,
        confirmDelay: TimeInterval = 0.25
    ) async -> Bool {
        guard isResponding(host: host, port: port, timeout: timeout) else { return false }
        try? await Task.sleep(nanoseconds: UInt64(confirmDelay * 1_000_000_000))
        if Task.isCancelled { return false }
        return isResponding(host: host, port: port, timeout: timeout)
    }

    /// Строка статуса ответа целиком должна начинаться с `HTTP/1.` или `HTTP/2`.
    static func isUsableHTTPStatusLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("HTTP/1.") || trimmed.hasPrefix("HTTP/2") else { return false }
        let parts = trimmed.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let code = Int(parts[1]), code >= 100, code < 500 else {
            return false
        }
        return true
    }

    private static func sendRequest(fd: Int32, host: String, port: Int, deadline: Date) -> Bool {
        let hostHeader = port == 80 ? host : "\(host):\(port)"
        let payload = Array("GET / HTTP/1.1\r\nHost: \(hostHeader)\r\nAccept: */*\r\nConnection: close\r\n\r\n".utf8)
        var offset = 0
        while offset < payload.count {
            let sent: Int = payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                return send(fd, base.advanced(by: offset), payload.count - offset, 0)
            }
            if sent > 0 {
                offset += sent
                continue
            }
            if sent < 0 && errno == EINTR { continue }
            if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if !waitFor(fd: fd, event: Int16(POLLOUT), deadline: deadline) { return false }
                continue
            }
            return false
        }
        return true
    }

    private static func readStatusLine(fd: Int32, deadline: Date) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(160)
        while bytes.count < 160 && Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            guard waitFor(fd: fd, event: Int16(POLLIN), deadline: min(deadline, Date().addingTimeInterval(0.25))) else {
                break
            }
            var chunk = [UInt8](repeating: 0, count: 64)
            let received = recv(fd, &chunk, chunk.count, 0)
            if received > 0 {
                bytes.append(contentsOf: chunk[0..<received])
                if bytes.contains(UInt8(ascii: "\n")) { break }
                continue
            }
            if received < 0 && errno == EINTR { continue }
            break
        }
        let lineBytes = bytes.prefix { $0 != UInt8(ascii: "\r") && $0 != UInt8(ascii: "\n") }
        return String(bytes: lineBytes, encoding: .ascii) ?? ""
    }

    private static func waitFor(fd: Int32, event: Int16, deadline: Date) -> Bool {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            var descriptor = pollfd(
                fd: fd,
                events: event,
                revents: 0
            )
            let milliseconds = Int32(max(1, min(remaining * 1000, 500)))
            let ready = poll(&descriptor, 1, milliseconds)
            if ready > 0 {
                return (descriptor.revents & event) != 0 || (descriptor.revents & Int16(POLLERR)) != 0
            }
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 { return false }
        }
    }
}
