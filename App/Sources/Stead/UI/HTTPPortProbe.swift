import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Проверка, что по адресу уже отвечает именно HTTP-служба приложения, а не
/// просто открыт TCP-порт. QEMU hostfwd принимает соединение сразу после
/// старта контейнера, до того как сервис внутри успевает подняться, поэтому
/// TCP-проба давала ложную «готовность» и зелёный индикатор горел, хотя
/// страница в браузере ещё недоступна.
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
                if isConnected && sendRequest(fd: fd, deadline: deadline) {
                    if waitFor(fd: fd, event: Int16(POLLIN), deadline: deadline) {
                        var byte: UInt8 = 0
                        let received = recv(fd, &byte, 1, 0)
                        if received > 0 {
                            close(fd)
                            return true
                        }
                    }
                }
                close(fd)
            }
            cursor = info.pointee.ai_next
        }
        return false
    }

    private static func sendRequest(fd: Int32, deadline: Date) -> Bool {
        let payload = Array("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8)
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
