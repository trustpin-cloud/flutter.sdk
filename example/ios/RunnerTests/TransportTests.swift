import Foundation
import XCTest
@testable import trustpin_sdk

/// A reply slot: the engine fulfils it once from any thread; the test waits.
final class PendingReply: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stored: TransportResult?

    var reply: TransportReply {
        { [self] result in
            lock.lock()
            stored = result
            lock.unlock()
            semaphore.signal()
        }
    }

    /// The result, or nil when none arrived within `timeout`.
    func wait(_ timeout: TimeInterval = 10) -> TransportResult? {
        if semaphore.wait(timeout: .now() + timeout) == .timedOut { return nil }
        semaphore.signal() // keep it readable for a later wait
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}

extension TransportResult {
    var errorCode: String? {
        if case let .failure(error) = self { return error.code }
        return nil
    }

    var value: Any? {
        if case let .success(value) = self { return value.value }
        return nil
    }

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

/// Routes every request to one plain URLSession whose delegate is the
/// transport's own delegate: no TrustPin, as the plan's unit tests require.
final class PlainProvider: TransportSessionProvider, @unchecked Sendable {
    let delegate = TransportSessionDelegate()
    let session: URLSession

    init() {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: PinnedSessions.configuration(), delegate: delegate,
                             delegateQueue: queue)
    }

    func route(instanceId: String?) throws -> TransportRoute {
        TransportRoute(session: session, delegate: delegate, verdictInstanceId: "default",
                       attestation: { _ in [:] })
    }
}

final class TransportTests: XCTestCase {

    private var provider: PlainProvider!
    private var engine: TransportEngine!
    private var server: LoopbackServer?
    private var nextId = 1

    override func setUp() {
        super.setUp()
        provider = PlainProvider()
        engine = TransportEngine(provider: provider, verdicts: HandshakeVerdicts())
        engine.attach(sessionToken: "test")
    }

    override func tearDown() {
        engine.detach()
        provider.session.invalidateAndCancel()
        server?.stop()
        server = nil
        super.tearDown()
    }

    private func start(_ url: String, method: String = "GET", headers: [String] = [],
                       body: Data? = nil, streamed: Bool = false,
                       followRedirects: Bool = true, maxRedirects: Int = 5) -> Int {
        let id = nextId
        nextId += 1
        let pending = PendingReply()
        engine.start(TransportStartParams(
            requestId: id, instanceId: nil, method: method, url: URL(string: url)!,
            headers: headers, body: body, streamedBody: streamed,
            followRedirects: followRedirects, maxRedirects: maxRedirects
        ), reply: pending.reply)
        let result = pending.wait()
        XCTAssertNotNil(result, "start replied")
        XCTAssertEqual(result?.isSuccess, true, "start succeeded")
        return id
    }

    private func head(_ id: Int) -> TransportResult? {
        let pending = PendingReply()
        engine.head(requestId: id, reply: pending.reply)
        return pending.wait()
    }

    private func read(_ id: Int, max: Int = 65536, timeout: TimeInterval = 10) -> TransportResult? {
        let pending = PendingReply()
        engine.read(requestId: id, max: max, reply: pending.reply)
        return pending.wait(timeout)
    }

    private func headers(of head: TransportResult?) -> [(String, String)] {
        guard let map = head?.value as? [String: Any], let flat = map["headers"] as? [String] else {
            return []
        }
        return stride(from: 0, to: flat.count - 1, by: 2).map { (flat[$0], flat[$0 + 1]) }
    }

    // MARK: - Request backpressure

    func testStreamedUploadBackpressure() throws {
        let release = DispatchSemaphore(value: 0)
        let received = LockedBox<Int?>(nil)
        server = try LoopbackServer(receiveBuffer: 16 * 1024) { conn in
            guard conn.readHead() != nil else { return }
            release.wait() // do not read the body until the test says so
            received.set(conn.readChunkedBodyLength())
            conn.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        let id = start("http://127.0.0.1:\(server!.port)/upload", method: "POST", streamed: true)
        let headReply = PendingReply()
        engine.head(requestId: id, reply: headReply.reply)

        let chunk = Data(repeating: 0x61, count: 65536)
        var accepted = 0
        var stalled: PendingReply?
        for _ in 0..<1024 { // up to 64 MiB
            let pending = PendingReply()
            engine.write(requestId: id, chunk: chunk, reply: pending.reply)
            guard let result = pending.wait(3) else {
                stalled = pending
                break
            }
            XCTAssertTrue(result.isSuccess)
            accepted += chunk.count
        }
        print("streamedUploadBackpressure: \(accepted) bytes accepted before a write stalled")
        XCTAssertNotNil(stalled, "a write stays pending while the server does not read")
        XCTAssertLessThan(accepted, 16 * 1024 * 1024, "bytes accepted while stalled are bounded")

        release.signal()
        XCTAssertEqual(stalled?.wait()?.isSuccess, true, "the pending write completes once the server reads")
        accepted += chunk.count
        for _ in 0..<4 {
            let pending = PendingReply()
            engine.write(requestId: id, chunk: chunk, reply: pending.reply)
            XCTAssertEqual(pending.wait()?.isSuccess, true)
            accepted += chunk.count
        }
        let finish = PendingReply()
        engine.finish(requestId: id, reply: finish.reply)
        XCTAssertEqual(finish.wait()?.isSuccess, true)
        let result = headReply.wait(20)
        XCTAssertEqual((result?.value as? [String: Any])?["status"] as? Int, 200)
        XCTAssertEqual(received.get(), accepted, "every accepted byte reached the server")
    }

    // MARK: - Response backpressure

    func testSuspendResumeOnBuffer() throws {
        let size = 8 * 1024 * 1024
        server = try LoopbackServer { conn in
            guard conn.readHead() != nil else { return }
            conn.write("HTTP/1.1 200 OK\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n")
            let block = Data(repeating: 0x62, count: 65536)
            for _ in 0..<(size / block.count) {
                if !conn.write(block) { return }
            }
        }
        let id = start("http://127.0.0.1:\(server!.port)/big")
        let result = head(id)
        XCTAssertEqual((result?.value as? [String: Any])?["contentLength"] as? Int, size)
        let request = try XCTUnwrap(engine.request(id))

        // Nobody reads: the transport suspends the task once its buffer is full.
        let deadline = Date().addingTimeInterval(10)
        while !request.isSuspended && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertTrue(request.isSuspended, "suspended above the high-water mark")
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertLessThan(request.bufferedBytes, 4 * 1024 * 1024, "buffer stays bounded while suspended")

        var total = 0
        while true {
            guard let chunk = read(id) else { return XCTFail("read timed out") }
            if case .failure(let error) = chunk { return XCTFail("read failed: \(error.code)") }
            guard let data = chunk.value as? Data else { break }
            XCTAssertLessThanOrEqual(data.count, 65536)
            total += data.count
        }
        XCTAssertEqual(total, size)
        XCTAssertGreaterThan(request.resumeCount, 0, "resumed below the low-water mark")
        XCTAssertNil(engine.request(id), "removed at end of body")
    }

    // MARK: - Redirect policy

    func testHttpsToHttpRefused() throws {
        server = try LoopbackServer { conn in
            _ = conn.readHead()
            conn.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        }
        // The https request's server accepts and never answers its handshake, so
        // the task is still running when the delegate is driven directly with a
        // redirect to the plain-http server.
        let hang = try LoopbackServer { conn in _ = conn.waitForPeerClose(timeout: 20) }
        defer { hang.stop() }
        let plainURL = URL(string: "http://127.0.0.1:\(server!.port)/after")!
        let httpsURL = "https://127.0.0.1:\(hang.port)/before"
        let id = start(httpsURL)
        let request = try XCTUnwrap(engine.request(id))
        let task = try XCTUnwrap(request.task)
        let response = HTTPURLResponse(url: URL(string: httpsURL)!, statusCode: 302,
                                       httpVersion: "HTTP/1.1", headerFields: ["Location": plainURL.absoluteString])!
        let decided = PendingReply()
        let followed = LockedBox<URLRequest?>(nil)
        provider.delegate.urlSession(provider.session, task: task, willPerformHTTPRedirection: response,
                                     newRequest: URLRequest(url: plainURL)) { next in
            followed.set(next)
            decided.reply(.success(TransportValue(value: nil)))
        }
        XCTAssertNotNil(decided.wait(), "the redirect decision completes")
        XCTAssertNil(followed.get(), "the http hop is refused")
        XCTAssertEqual(head(id)?.errorCode, "INSECURE_REDIRECT")
        let deadline = Date().addingTimeInterval(5)
        while task.state != .completed && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertNotEqual(task.state, .running, "the task is cancelled")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(server!.connections, 0, "nothing reached the http server")
    }

    /// Not in the plan's list: the redirect policy end to end over loopback.
    func testRedirectPolicy() throws {
        let authSeen = LockedBox<[String: String?]>([:])
        let cookieSeen = LockedBox<[String: String?]>([:])
        server = try LoopbackServer { conn in
            while let head = conn.readHead() {
                let path = head.line.split(separator: " ")[1]
                let auth = head.headers.first { $0.0.lowercased() == "authorization" }?.1
                authSeen.set(authSeen.get().merging([String(path): auth]) { $1 })
                let cookie = head.headers.first { $0.0.lowercased() == "cookie" }?.1
                cookieSeen.set(cookieSeen.get().merging([String(path): cookie]) { $1 })
                if let length = head.headers.first(where: { $0.0.lowercased() == "content-length" }) {
                    _ = conn.readExactly(Int(length.1) ?? 0)
                } else if head.headers.contains(where: { $0.0.lowercased() == "transfer-encoding" }) {
                    _ = conn.readChunkedBodyLength()
                }
                let port = String(head.headers.first { $0.0.lowercased() == "host" }!.1.split(separator: ":")[1])
                switch path {
                case "/a": conn.write("HTTP/1.1 302 Found\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n")
                case "/b": conn.write("HTTP/1.1 301 Moved\r\nLocation: http://localhost:\(port)/c\r\nContent-Length: 0\r\n\r\n")
                case "/t": conn.write("HTTP/1.1 307 Temporary\r\nLocation: /c\r\nContent-Length: 0\r\n\r\n")
                default: conn.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                }
            }
        }
        let base = "http://127.0.0.1:\(server!.port)"

        let id = start(base + "/a", headers: ["Authorization", "Bearer x", "Cookie", "k=v"])
        let map = try XCTUnwrap(head(id)?.value as? [String: Any])
        XCTAssertEqual(map["status"] as? Int, 200)
        XCTAssertEqual(map["url"] as? String, "http://localhost:\(server!.port)/c")
        let redirects = try XCTUnwrap(map["redirects"] as? [[String: Any]])
        XCTAssertEqual(redirects.map { $0["status"] as? Int }, [302, 301])
        XCTAssertEqual(redirects.map { $0["method"] as? String }, ["GET", "GET"])
        XCTAssertEqual(redirects.last?["url"] as? String, "http://localhost:\(server!.port)/c")
        XCTAssertEqual(authSeen.get()["/a"] ?? nil, "Bearer x", "the first request carries credentials")
        // URLSession itself drops Authorization on every redirect hop, same origin
        // included (stricter than dart:io); the transport's rule covers the rest.
        XCTAssertEqual(authSeen.get()["/c"] ?? "missing", nil, "another host gets no Authorization")
        XCTAssertEqual(cookieSeen.get()["/b"] ?? nil, "k=v", "same origin keeps the cookie")
        XCTAssertEqual(cookieSeen.get()["/c"] ?? "missing", nil, "another host gets no cookie")

        let limited = start(base + "/a", maxRedirects: 1)
        XCTAssertEqual(head(limited)?.errorCode, "REDIRECT_LIMIT")

        let unfollowed = start(base + "/a", followRedirects: false)
        XCTAssertEqual((head(unfollowed)?.value as? [String: Any])?["status"] as? Int, 302)

        let streamed = start(base + "/t", method: "POST", streamed: true)
        let headReply = PendingReply()
        engine.head(requestId: streamed, reply: headReply.reply)
        let write = PendingReply()
        engine.write(requestId: streamed, chunk: Data("body".utf8), reply: write.reply)
        _ = write.wait()
        let finish = PendingReply()
        engine.finish(requestId: streamed, reply: finish.reply)
        _ = finish.wait()
        XCTAssertEqual(headReply.wait()?.errorCode, "BODY_NOT_REPLAYABLE")
    }

    // MARK: - Headers

    func testSetCookieSplit() throws {
        XCTAssertEqual(
            TransportHeaders.splitSetCookie("a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/, b=2, c=3; HttpOnly"),
            ["a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/", "b=2", "c=3; HttpOnly"]
        )
        server = try LoopbackServer { conn in
            _ = conn.readHead()
            conn.write("HTTP/1.1 200 OK\r\n"
                + "Set-Cookie: a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/\r\n"
                + "Set-Cookie: b=2\r\n"
                + "Content-Length: 0\r\nConnection: close\r\n\r\n")
        }
        let id = start("http://127.0.0.1:\(server!.port)/cookies")
        let cookies = headers(of: head(id)).filter { $0.0.lowercased() == "set-cookie" }.map(\.1)
        XCTAssertEqual(cookies, ["a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/", "b=2"])
    }

    func testMultiValueFold() throws {
        let seen = LockedBox<[String]>([])
        server = try LoopbackServer { conn in
            guard let head = conn.readHead() else { return }
            seen.set(head.headers.filter { $0.0.lowercased() == "x-multi" }.map(\.1))
            conn.write("HTTP/1.1 200 OK\r\nX-Resp: 1\r\nX-Resp: 2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        let id = start("http://127.0.0.1:\(server!.port)/multi", headers: ["X-Multi", "a", "X-Multi", "b"])
        let response = headers(of: head(id)).filter { $0.0.lowercased() == "x-resp" }.map(\.1)
        // URLSession folds repeated names into one comma-joined value, both ways.
        XCTAssertEqual(seen.get().count, 1)
        XCTAssertEqual(seen.get().first?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) },
                       ["a", "b"])
        XCTAssertEqual(response.count, 1)
        XCTAssertEqual(response.first?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) },
                       ["1", "2"])
    }

    // MARK: - Cancel

    func testCancelIsIdempotent() throws {
        let closed = DispatchSemaphore(value: 0)
        server = try LoopbackServer { conn in
            guard conn.readHead() != nil else { return }
            // Never answers; reports when the client goes away.
            if conn.waitForPeerClose(timeout: 20) { closed.signal() }
        }
        let id = start("http://127.0.0.1:\(server!.port)/hold")
        let pendingHead = PendingReply()
        engine.head(requestId: id, reply: pendingHead.reply)
        XCTAssertNil(pendingHead.wait(0.5), "no head yet")

        let first = PendingReply()
        engine.cancel(requestId: id, reply: first.reply)
        XCTAssertEqual(first.wait()?.isSuccess, true)
        let second = PendingReply()
        engine.cancel(requestId: id, reply: second.reply)
        XCTAssertEqual(second.wait()?.isSuccess, true, "a second cancel is a no-op")

        XCTAssertEqual(pendingHead.wait()?.errorCode, "CANCELLED", "the pending head fails")
        XCTAssertEqual(read(id)?.errorCode, "CANCELLED", "the request is gone")
        XCTAssertNil(engine.request(id))
        XCTAssertEqual(closed.wait(timeout: .now() + 10), .success, "the connection is closed")
    }
}

/// A value shared between a server thread and the test.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}
