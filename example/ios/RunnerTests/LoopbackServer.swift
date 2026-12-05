import Foundation

/// A plain-HTTP test server on 127.0.0.1 with blocking BSD sockets: each
/// connection runs `script` on its own thread, so a test decides exactly when
/// the server reads and writes (and when it does not read at all).
final class LoopbackServer: @unchecked Sendable {

    let port: Int
    private let listener: Int32
    private let lock = NSLock()
    private var accepted = 0
    private var open: [LoopbackConnection] = []
    private var stopped = false

    /// Number of connections accepted so far.
    var connections: Int {
        lock.lock(); defer { lock.unlock() }
        return accepted
    }

    /// - Parameter receiveBuffer: `SO_RCVBUF` of accepted sockets, to make the
    ///   kernel stop accepting bytes early when the script does not read.
    init(receiveBuffer: Int32? = nil, script: @escaping @Sendable (LoopbackConnection) -> Void) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if var size = receiveBuffer {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        listener = fd
        port = Int(UInt16(bigEndian: out.sin_port))
        let thread = Thread { [weak self] in self?.acceptLoop(script) }
        thread.start()
    }

    private func acceptLoop(_ script: @escaping @Sendable (LoopbackConnection) -> Void) {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 { return }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            if stopped { lock.unlock(); close(client); return }
            accepted += 1
            let connection = LoopbackConnection(fd: client)
            open.append(connection)
            lock.unlock()
            Thread { script(connection); connection.close() }.start()
        }
    }

    /// Idempotent: tests call it and `deinit` calls it again. A second
    /// close of the listener, or a shutdown of a connection its thread had
    /// already closed, would hit whatever socket reused that descriptor
    /// number since (another test's server: connection refused).
    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true
        let connections = open
        open = []
        lock.unlock()
        shutdown(listener, SHUT_RDWR)
        close(listener)
        for connection in connections { connection.shutdownIfOpen() }
    }

    deinit { stop() }
}

/// One accepted connection, used from its script thread only (and
/// `shutdownIfOpen` from the server's `stop`).
final class LoopbackConnection: @unchecked Sendable {
    private let fd: Int32
    private var buffer = Data()
    private let closeLock = NSLock()
    private var closed = false

    init(fd: Int32) { self.fd = fd }

    /// Reads more bytes into the buffer; false at end of stream or error.
    private func fill() -> Bool {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &chunk, chunk.count, 0)
        if n <= 0 { return false }
        buffer.append(chunk, count: n)
        return true
    }

    /// The request line and the header lines, in order, or nil at end of stream.
    func readHead() -> (line: String, headers: [(String, String)])? {
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            if !fill() { return nil }
        }
        let range = buffer.range(of: separator)!
        let text = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
        buffer = Data(buffer[range.upperBound...])
        var lines = text.components(separatedBy: "\r\n")
        let first = lines.removeFirst()
        let headers = lines.compactMap { line -> (String, String)? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]),
                    line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        return (first, headers)
    }

    func readExactly(_ count: Int) -> Data? {
        while buffer.count < count {
            if !fill() { return nil }
        }
        let out = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        return out
    }

    private func readLine() -> String? {
        let crlf = Data("\r\n".utf8)
        while buffer.range(of: crlf) == nil {
            if !fill() { return nil }
        }
        let range = buffer.range(of: crlf)!
        let line = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
        buffer = Data(buffer[range.upperBound...])
        return line
    }

    /// Reads a chunked request body to its end; returns the decoded length.
    func readChunkedBodyLength() -> Int? {
        var total = 0
        while true {
            guard let sizeLine = readLine(),
                  let size = Int(sizeLine.split(separator: ";")[0], radix: 16) else { return nil }
            if size == 0 {
                _ = readLine()
                return total
            }
            guard readExactly(size) != nil, readLine() != nil else { return nil }
            total += size
        }
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { raw in
                send(fd, raw.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    @discardableResult
    func write(_ text: String) -> Bool { write(Data(text.utf8)) }

    /// Waits until the peer closes the connection (or `timeout` passes).
    func waitForPeerClose(timeout: TimeInterval) -> Bool {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n == 0 { return true }
            if n < 0 { return errno == ECONNRESET }
        }
    }

    func close() {
        closeLock.lock(); defer { closeLock.unlock() }
        if closed { return }
        closed = true
        Darwin.close(fd)
    }

    /// Unblocks the script (server stop) unless the descriptor is closed.
    func shutdownIfOpen() {
        closeLock.lock(); defer { closeLock.unlock() }
        if !closed { shutdown(fd, SHUT_RDWR) }
    }
}
