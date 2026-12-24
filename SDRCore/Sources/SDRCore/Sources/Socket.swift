import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Dünne Hülle um einen TCP-Socket; läuft unter Linux, macOS und iPadOS.
/// `shutdown()` darf aus jedem Thread kommen und beendet blockierte Aufrufe.
public final class Socket: @unchecked Sendable {

    private let descriptor: Int32

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, &on, size)
        #if canImport(Darwin)
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
        #endif
    }

    /// Erst wenn niemand den Socket mehr benutzt, wird die Nummer frei.
    deinit { close(descriptor) }

    public static func connect(host: String, port: Int, timeout: Double) throws(SourceError) -> Socket {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else {
            throw .unknownHost(host)
        }
        defer { freeaddrinfo(first) }

        // Ein Name kann auf mehrere Adressen führen, auch auf veraltete. Jede bekommt
        // ihren Teil der Zeit, damit eine tote die anderen nicht aufhält.
        let deadline = Date().addingTimeInterval(timeout)
        let candidates = Array(sequence(first: first, next: { $0.pointee.ai_next }))
        for (index, info) in candidates.enumerated() {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            var connected = platformConnect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0
            if !connected && errno == EINPROGRESS {
                var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let wait = Int32(max(deadline.timeIntervalSinceNow, 0) / Double(candidates.count - index) * 1000)
                if poll(&poller, 1, wait) == 1 {
                    var status: Int32 = 0
                    var size = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &status, &size)
                    connected = status == 0
                }
            }
            if connected {
                _ = fcntl(fd, F_SETFL, flags)
                return Socket(fd)
            }
            close(fd)
        }
        throw .unreachable("\(host):\(port)")
    }

    /// Die Gegenstelle als Zahlenadresse; damit entfällt bei weiteren Verbindungen die Namensauflösung.
    public var peer: String? {
        var address = sockaddr_storage()
        var size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var text = [CChar](repeating: 0, count: 256)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                getpeername(descriptor, pointer, &size) == 0
                    ? getnameinfo(pointer, size, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) : -1
            }
        }
        return result == 0 ? String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
    }

    /// Danach gilt `write` als gescheitert, wenn die Gegenstelle nichts mehr abnimmt.
    public func setWriteTimeout(_ seconds: Double) {
        var time = timeval()
        time.tv_sec = .init(seconds)
        time.tv_usec = .init((seconds - seconds.rounded(.down)) * 1e6)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    public enum ReadResult { case data(Int), timeout, closed }

    /// Liest, was gerade da ist, höchstens `buffer.count` Byte.
    public func read(into buffer: UnsafeMutableRawBufferPointer, timeout: Double) -> ReadResult {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&poller, 1, Int32(timeout * 1000))
        if ready == 0 || (ready < 0 && errno == EINTR) { return .timeout }
        guard ready > 0 else { return .closed }
        let count = recv(descriptor, buffer.baseAddress!, buffer.count, 0)
        return count > 0 ? .data(count) : .closed
    }

    /// Schreibt alles; false, wenn die Verbindung weg ist.
    @discardableResult
    public func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        var sent = 0
        while sent < bytes.count {
            let count = send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, flags)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }

    @discardableResult
    public func write(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { write($0) }
    }

    public func shutdown() {
        platformShutdown(descriptor)
    }

    // MARK: - Server

    /// Öffnet einen Server-Socket; Port 0 wählt einen freien.
    public static func listen(port: Int, localOnly: Bool) -> Socket? {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return nil }
        let result = Socket(fd)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = in_addr_t(localOnly ? 0x7F00_0001 : 0).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, platformListen(fd, 4) == 0 else { return nil }
        return result
    }

    public var localPort: Int {
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// Wartet auf eine Verbindung; nil nach Ablauf der Zeit oder am Ende.
    public func accept(timeout: Double) -> Socket? {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, Int32(timeout * 1000)) == 1 else { return nil }
        let fd = platformAccept(descriptor)
        return fd >= 0 ? Socket(fd) : nil
    }
}

// Die C-Funktionen heißen wie die Methoden oben.
private func platformConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ size: socklen_t) -> Int32 {
    connect(fd, address!, size)
}

private func platformListen(_ fd: Int32, _ backlog: Int32) -> Int32 { listen(fd, backlog) }

private func platformAccept(_ fd: Int32) -> Int32 { accept(fd, nil, nil) }

private func platformShutdown(_ fd: Int32) {
    #if canImport(Glibc)
    _ = shutdown(fd, Int32(SHUT_RDWR))
    #else
    _ = shutdown(fd, SHUT_RDWR)
    #endif
}
