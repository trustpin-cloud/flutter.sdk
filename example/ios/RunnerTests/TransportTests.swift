import Foundation
import XCTest
import TrustPinKit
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

/// Routes every request to one plain URLSession whose tasks have the
/// transport's own task delegate: no TrustPin, as the plan's unit tests require.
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
        TransportRoute(session: session, taskDelegate: { $0 }, verdictInstanceId: "default",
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
        engine.attach(sessionToken: "test", root: true)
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
                       followRedirects: Bool = true, maxRedirects: Int = 5,
                       token: String = "test", id fixedId: Int? = nil) -> Int {
        let id = fixedId ?? nextId
        if fixedId == nil { nextId += 1 }
        let pending = PendingReply()
        engine.start(TransportStartParams(
            sessionToken: token,
            requestId: id, instanceId: nil, method: method, url: URL(string: url)!,
            headers: headers, body: body, streamedBody: streamed,
            followRedirects: followRedirects, maxRedirects: maxRedirects
        ), reply: pending.reply)
        let result = pending.wait()
        XCTAssertNotNil(result, "start replied")
        XCTAssertEqual(result?.isSuccess, true, "start succeeded")
        return id
    }

    private func head(_ id: Int, token: String = "test") -> TransportResult? {
        let pending = PendingReply()
        engine.head(token: token, requestId: id, reply: pending.reply)
        return pending.wait()
    }

    private func read(_ id: Int, max: Int = 65536, timeout: TimeInterval = 10,
                      token: String = "test") -> TransportResult? {
        let pending = PendingReply()
        engine.read(token: token, requestId: id, max: max, reply: pending.reply)
        return pending.wait(timeout)
    }

    private func call(_ method: (String, Int, @escaping TransportReply) -> Void,
                      token: String, id: Int) -> PendingReply {
        let pending = PendingReply()
        method(token, id, pending.reply)
        return pending
    }

    /// A server that answers each request with its path, after `delay`.
    private func echoServer(delay: TimeInterval = 0) throws -> LoopbackServer {
        try LoopbackServer { conn in
            guard let head = conn.readHead() else { return }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            let path = String(head.line.split(separator: " ")[1].dropFirst())
            conn.write("HTTP/1.1 200 OK\r\nContent-Length: \(path.utf8.count)\r\nConnection: close\r\n\r\n\(path)")
        }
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
        engine.head(token: "test", requestId: id, reply: headReply.reply)

        let chunk = Data(repeating: 0x61, count: 65536)
        var accepted = 0
        var stalled: PendingReply?
        for _ in 0..<1024 { // up to 64 MiB
            let pending = PendingReply()
            engine.write(token: "test", requestId: id, chunk: chunk, reply: pending.reply)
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
            engine.write(token: "test", requestId: id, chunk: chunk, reply: pending.reply)
            XCTAssertEqual(pending.wait()?.isSuccess, true)
            accepted += chunk.count
        }
        let finish = PendingReply()
        engine.finish(token: "test", requestId: id, reply: finish.reply)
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
        let request = try XCTUnwrap(engine.request(token: "test", id))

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
        XCTAssertNil(engine.request(token: "test", id), "removed at end of body")
    }

    /// A 200 MB body read slowly. The native buffer must stay bounded
    /// however fast the server sends and however late Dart reads.
    func testLargeBodySlowReaderKeepsTheBufferBounded() throws {
        let size = 200 * 1024 * 1024
        let bound = 4 * 1024 * 1024
        server = try LoopbackServer { conn in
            guard conn.readHead() != nil else { return }
            conn.write("HTTP/1.1 200 OK\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n")
            let block = Data(repeating: 0x62, count: 256 * 1024)
            for _ in 0..<(size / block.count) {
                if !conn.write(block) { return }
            }
        }
        let id = start("http://127.0.0.1:\(server!.port)/big")
        XCTAssertEqual((head(id)?.value as? [String: Any])?["contentLength"] as? Int, size)
        let request = try XCTUnwrap(engine.request(token: "test", id))

        // Dart is late, then slow: a pause, then a short pause every 16 reads.
        Thread.sleep(forTimeInterval: 2)
        var total = 0
        var reads = 0
        while true {
            guard let chunk = read(id, timeout: 30) else { return XCTFail("read timed out") }
            if case .failure(let error) = chunk { return XCTFail("read failed: \(error.code)") }
            guard let data = chunk.value as? Data else { break }
            total += data.count
            reads += 1
            if reads % 16 == 0 { Thread.sleep(forTimeInterval: 0.002) }
        }
        XCTAssertEqual(total, size)
        XCTAssertLessThanOrEqual(request.peakBufferedBytes, bound,
                                 "native buffer peaked at \(request.peakBufferedBytes) bytes")
    }

    /// A body far smaller than a read batch reaches Dart at once.
    func testSmallBodyIsDeliveredPromptly() throws {
        server = try LoopbackServer { conn in
            guard conn.readHead() != nil else { return }
            conn.write("HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n0123456789")
        }
        let id = start("http://127.0.0.1:\(server!.port)/small")
        XCTAssertNotNil(head(id))
        let begin = Date()
        let chunk = read(id, timeout: 3)
        let elapsed = Date().timeIntervalSince(begin)
        XCTAssertEqual(chunk?.value as? Data, Data("0123456789".utf8))
        XCTAssertLessThan(elapsed, 0.5, "10 bytes took \(elapsed) s")
        let end = read(id, timeout: 3)
        XCTAssertEqual(end?.isSuccess, true)
        XCTAssertNil(end?.value, "end of body")
    }

    /// A body that trickles in: each piece reaches Dart while the body is
    /// incomplete. The server sends the next piece only once the test has
    /// read the previous one, so a piece held back for a fuller batch is
    /// never delivered (the read times out). The body has a content type
    /// URLSession does not sniff: without one (or with `text/plain`) it holds
    /// the response head until it has 512 bytes or the end of the body.
    func testSlowTrickleIsDeliveredPromptly() throws {
        let pieces = 5
        let next = DispatchSemaphore(value: 0)
        server = try LoopbackServer { conn in
            guard conn.readHead() != nil else { return }
            conn.write("HTTP/1.1 200 OK\r\nContent-Length: \(pieces * 10)\r\n"
                       + "Content-Type: application/json\r\nConnection: close\r\n\r\n")
            for piece in 0..<pieces {
                conn.write(String(repeating: "\(piece)", count: 10))
                if next.wait(timeout: .now() + 5) == .timedOut { return }
            }
        }
        let id = start("http://127.0.0.1:\(server!.port)/trickle")
        XCTAssertNotNil(head(id))
        var worst = 0.0
        for piece in 0..<pieces {
            let begin = Date()
            var got = Data()
            while got.count < 10 {
                guard let chunk = read(id, timeout: 3), let data = chunk.value as? Data else {
                    return XCTFail("piece \(piece) not delivered")
                }
                got.append(data)
            }
            worst = max(worst, Date().timeIntervalSince(begin))
            XCTAssertEqual(got, Data(String(repeating: "\(piece)", count: 10).utf8))
            next.signal()
        }
        XCTAssertLessThan(worst, 0.5, "slowest piece took \(worst) s")
        let end = read(id, timeout: 3)
        XCTAssertEqual(end?.isSuccess, true)
        XCTAssertNil(end?.value, "end of body")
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
        let request = try XCTUnwrap(engine.request(token: "test", id))
        let bound = Date().addingTimeInterval(5)
        while request.task == nil && Date() < bound { Thread.sleep(forTimeInterval: 0.02) }
        let task = try XCTUnwrap(request.task)
        let response = HTTPURLResponse(url: URL(string: httpsURL)!, statusCode: 302,
                                       httpVersion: "HTTP/1.1", headerFields: ["Location": plainURL.absoluteString])!
        let decided = PendingReply()
        let followed = LockedBox<URLRequest?>(nil)
        TransportTaskDelegate(request).urlSession(provider.session, task: task, willPerformHTTPRedirection: response,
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
        engine.head(token: "test", requestId: streamed, reply: headReply.reply)
        let write = PendingReply()
        engine.write(token: "test", requestId: streamed, chunk: Data("body".utf8), reply: write.reply)
        _ = write.wait()
        let finish = PendingReply()
        engine.finish(token: "test", requestId: streamed, reply: finish.reply)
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

    // MARK: - Sessions: (token, id) keys, root and background attach

    func testSameIdUnderTwoTokensStaysSeparate() throws {
        server = try echoServer()
        engine.attach(sessionToken: "background", root: false)
        let port = server!.port
        _ = start("http://127.0.0.1:\(port)/for-root", token: "test", id: 1)
        _ = start("http://127.0.0.1:\(port)/for-background", token: "background", id: 1)

        XCTAssertEqual(head(1, token: "background")?.isSuccess, true)
        XCTAssertEqual(read(1, token: "background")?.value as? Data, Data("for-background".utf8))
        let cancel = call(engine.cancel, token: "background", id: 1)
        XCTAssertEqual(cancel.wait()?.isSuccess, true)
        XCTAssertEqual(read(1, token: "background")?.errorCode, "INVALID_ARGUMENTS", "gone")

        XCTAssertEqual(head(1)?.isSuccess, true)
        XCTAssertEqual(read(1)?.value as? Data, Data("for-root".utf8), "the root request is its own")
    }

    func testCallsForAnotherSessionsIdNeverTouchIt() throws {
        server = try echoServer(delay: 1)
        engine.attach(sessionToken: "background", root: false)
        let id = start("http://127.0.0.1:\(server!.port)/root-only", id: 7)
        let rootHead = PendingReply()
        engine.head(token: "test", requestId: id, reply: rootHead.reply)

        XCTAssertEqual(head(7, token: "background")?.errorCode, "INVALID_ARGUMENTS")
        XCTAssertEqual(read(7, token: "background")?.errorCode, "INVALID_ARGUMENTS")
        XCTAssertEqual(call({ self.engine.write(token: $0, requestId: $1, chunk: Data([1]), reply: $2) },
                            token: "background", id: 7).wait()?.errorCode, "INVALID_ARGUMENTS")
        XCTAssertEqual(call(engine.finish, token: "background", id: 7).wait()?.errorCode, "INVALID_ARGUMENTS")
        XCTAssertEqual(call(engine.cancel, token: "background", id: 7).wait()?.isSuccess, true,
                       "cancel stays idempotent")
        XCTAssertEqual(head(7, token: "unknown")?.errorCode, "INVALID_ARGUMENTS")

        XCTAssertNotNil(engine.request(token: "test", 7), "the root request is untouched")
        XCTAssertEqual((rootHead.wait()?.value as? [String: Any])?["status"] as? Int, 200)
    }

    func testNonRootAttachDoesNotCancel() throws {
        server = try echoServer(delay: 1)
        let id = start("http://127.0.0.1:\(server!.port)/slow")
        let rootHead = PendingReply()
        engine.head(token: "test", requestId: id, reply: rootHead.reply)

        engine.attach(sessionToken: "background", root: false)

        XCTAssertNil(rootHead.wait(0.3), "not cancelled")
        XCTAssertEqual((rootHead.wait()?.value as? [String: Any])?["status"] as? Int, 200)
    }

    func testRootAttachCancelsStaleTokens() throws {
        server = try echoServer(delay: 5)
        engine.attach(sessionToken: "background", root: false)
        let port = server!.port
        _ = start("http://127.0.0.1:\(port)/a", id: 1)
        _ = start("http://127.0.0.1:\(port)/b", token: "background", id: 1)
        let rootHead = PendingReply()
        engine.head(token: "test", requestId: 1, reply: rootHead.reply)
        let backgroundHead = PendingReply()
        engine.head(token: "background", requestId: 1, reply: backgroundHead.reply)

        // Hot restart: the new root isolate attaches with another token.
        engine.attach(sessionToken: "after-restart", root: true)

        XCTAssertEqual(rootHead.wait()?.errorCode, "CANCELLED")
        XCTAssertEqual(backgroundHead.wait()?.errorCode, "CANCELLED")
        XCTAssertNil(engine.request(token: "test", 1))
        XCTAssertNil(engine.request(token: "background", 1))
        // A stale session cannot start again.
        let late = PendingReply()
        engine.start(TransportStartParams(
            sessionToken: "test", requestId: 2, instanceId: nil, method: "GET",
            url: URL(string: "http://127.0.0.1:\(port)/late")!, headers: [], body: nil,
            streamedBody: false, followRedirects: true, maxRedirects: 5), reply: late.reply)
        XCTAssertEqual(late.wait()?.errorCode, "INVALID_ARGUMENTS")
    }

    func testFirstRootAttachKeepsBackgroundSessionsOfTheSameRun() throws {
        engine.detach()
        engine = TransportEngine(provider: provider, verdicts: HandshakeVerdicts())
        server = try echoServer(delay: 1)
        // A background isolate makes the first request of the run.
        engine.attach(sessionToken: "background", root: false)
        let id = start("http://127.0.0.1:\(server!.port)/bg", token: "background")
        let backgroundHead = PendingReply()
        engine.head(token: "background", requestId: id, reply: backgroundHead.reply)

        engine.attach(sessionToken: "test", root: true)

        XCTAssertNil(backgroundHead.wait(0.3), "not cancelled")
        XCTAssertEqual((backgroundHead.wait()?.value as? [String: Any])?["status"] as? Int, 200)
    }

    func testStartAfterDetachAddsNoEntry() throws {
        server = try echoServer()
        engine.detach()
        let pending = PendingReply()
        engine.start(TransportStartParams(
            sessionToken: "test", requestId: 1, instanceId: nil, method: "GET",
            url: URL(string: "http://127.0.0.1:\(server!.port)/late")!, headers: [], body: nil,
            streamedBody: false, followRedirects: true, maxRedirects: 5), reply: pending.reply)
        XCTAssertEqual(pending.wait()?.errorCode, "CANCELLED")
        XCTAssertNil(engine.request(token: "test", 1))
    }

    // MARK: - Streamed body: no polling, prompt cancel

    /// A request whose task never runs: nothing reads its body stream, so a
    /// write stalls once the 256 KiB bound pair is full.
    private func stalledUpload() -> (TransportRequest, PendingReply) {
        let request = TransportRequest(
            params: TransportStartParams(
                sessionToken: "test", requestId: 1, instanceId: nil, method: "POST",
                url: URL(string: "http://127.0.0.1:9/never")!, headers: [], body: nil,
                streamedBody: true, followRedirects: true, maxRedirects: 5),
            instanceId: "default", verdicts: HandshakeVerdicts())
        let chunk = Data(repeating: 0x62, count: 65536)
        for index in 0..<64 {
            let pending = PendingReply()
            request.write(chunk, pending.reply)
            if pending.wait(0.5) == nil {
                XCTAssertGreaterThanOrEqual(index, 1, "some bytes are accepted first")
                return (request, pending)
            }
        }
        XCTFail("no write stalled")
        return (request, PendingReply())
    }

    func testStalledWriteDoesNotOccupyTheWriter() {
        let (request, stalled) = stalledUpload()
        // With a polling writer the body queue stays busy until the write ends.
        XCTAssertTrue(request.writerResponds(within: 0.2), "the writer is free while a write waits")
        request.cancel()
        XCTAssertEqual(stalled.wait(1)?.errorCode, "CANCELLED")
    }

    func testCancelReleasesAStalledWritePromptly() {
        let (request, stalled) = stalledUpload()
        let started = Date()
        request.cancel()
        XCTAssertEqual(stalled.wait(1)?.errorCode, "CANCELLED")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }

    /// The response completes while a write waits: the write is answered
    /// and the body stream closed, as on Android.
    func testCompletionReleasesAWaitingWrite() throws {
        let (request, stalled) = stalledUpload()
        complete(request)
        XCTAssertEqual(stalled.wait(1)?.errorCode, "CONNECTION_FAILED", "the waiting write is answered")
        XCTAssertEqual(request.bodyStreamStatus, .closed)

        let late = PendingReply()
        request.write(Data([1]), late.reply)
        XCTAssertEqual(late.wait(1)?.errorCode, "CONNECTION_FAILED")
        XCTAssertEqual(request.bodyStreamStatus, .closed, "not reopened")
        let finish = PendingReply()
        request.finishBody(finish.reply)
        XCTAssertEqual(finish.wait(1)?.isSuccess, true, "finishing a closed body is a no-op")
    }

    /// A write that arrives after the response completed opens nothing.
    func testWriteAfterCompletionDoesNotOpenTheStream() throws {
        let request = TransportRequest(
            params: TransportStartParams(
                sessionToken: "test", requestId: 1, instanceId: nil, method: "POST",
                url: URL(string: "http://127.0.0.1:9/never")!, headers: [], body: nil,
                streamedBody: true, followRedirects: true, maxRedirects: 5),
            instanceId: "default", verdicts: HandshakeVerdicts())
        complete(request)
        XCTAssertTrue(request.writerResponds(within: 1))
        let late = PendingReply()
        request.write(Data([1]), late.reply)
        XCTAssertEqual(late.wait(1)?.errorCode, "CONNECTION_FAILED")
        XCTAssertFalse(request.bodyStreamOpened, "a closed body stream is never opened or scheduled")
    }

    /// Delivers a head and the end of the body, as the response pump does.
    private func complete(_ request: TransportRequest) {
        let url = URL(string: "http://127.0.0.1:9/never")!
        let response = HTTPURLResponse(url: url, statusCode: 413, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "0"])!
        XCTAssertTrue(request.receive(response: response))
        request.completeBody()
    }

    // MARK: - Session table: idle background sessions leave it

    /// Many background isolates, one request each: the table stays bounded.
    func testIdleBackgroundSessionsLeaveTheTable() throws {
        server = try echoServer()
        for index in 0..<30 {
            let token = "background-\(index)"
            engine.attach(sessionToken: token, root: false)
            let id = start("http://127.0.0.1:\(server!.port)/bg", token: token)
            XCTAssertEqual(head(id, token: token)?.isSuccess, true)
            while let chunk = read(id, token: token), chunk.value != nil {}
            XCTAssertNil(engine.request(token: token, id))
            engine.detachSession(token: token)
        }
        XCTAssertEqual(engine.sessionCount, 1, "only the root session stays")
    }

    /// Dart detaches as soon as it hears its last request's end (end of
    /// body or an error). The request has left the table by then, so the
    /// session leaves too: the reply comes after the removal, as on Android.
    func testTheEndIsAnsweredAfterTheRequestLeftTheTable() throws {
        server = try echoServer()
        let engine = self.engine!
        // Replies that detach the session before returning, as an
        // immediate Dart `detach` handled before the reply thread goes on.
        func detaching(_ pending: PendingReply, _ token: String,
                       when ended: @escaping (TransportResult) -> Bool) -> TransportReply {
            { result in
                if ended(result) { engine.detachSession(token: token) }
                pending.reply(result)
            }
        }

        // End of body.
        engine.attach(sessionToken: "eof", root: false)
        let id = start("http://127.0.0.1:\(server!.port)/eof", token: "eof")
        XCTAssertEqual(head(id, token: "eof")?.isSuccess, true)
        var ended = false
        for _ in 0..<10 where !ended {
            let pending = PendingReply()
            engine.read(token: "eof", requestId: id, max: 65536,
                        reply: detaching(pending, "eof") { $0.isSuccess && $0.value == nil })
            guard let result = pending.wait() else { break }
            ended = result.isSuccess && result.value == nil
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(engine.sessionCount, 1, "the session left with its last request")

        // An error through the head.
        engine.attach(sessionToken: "error", root: false)
        let failing = start("http://127.0.0.1:9/refused", token: "error")
        let pending = PendingReply()
        engine.head(token: "error", requestId: failing,
                    reply: detaching(pending, "error") { $0.errorCode != nil })
        XCTAssertNotNil(pending.wait()?.errorCode)
        XCTAssertEqual(engine.sessionCount, 1, "the session left with its failed request")
    }

    func testDetachKeepsTheRootAndSessionsWithLiveRequests() throws {
        server = try echoServer(delay: 1)
        engine.attach(sessionToken: "background", root: false)
        let id = start("http://127.0.0.1:\(server!.port)/bg", token: "background")
        let backgroundHead = PendingReply()
        engine.head(token: "background", requestId: id, reply: backgroundHead.reply)

        engine.detachSession(token: "background")
        engine.detachSession(token: "test")

        XCTAssertNil(backgroundHead.wait(0.3), "not cancelled")
        XCTAssertEqual((backgroundHead.wait()?.value as? [String: Any])?["status"] as? Int, 200)
        XCTAssertEqual(engine.sessionCount, 2)
    }

    func testReattachAfterDetachKeepsTheRunRule() throws {
        let run = engine.attach(sessionToken: "background", root: false).value as? Int
        XCTAssertNotNil(run, "attach answers the run")
        engine.detachSession(token: "background")
        XCTAssertEqual(engine.sessionCount, 1)

        // Same run: the session comes back.
        XCTAssertEqual(engine.attach(sessionToken: "background", root: false, run: run).value as? Int, run)
        engine.detachSession(token: "background")

        // Hot restart: a session of the earlier run cannot come back.
        engine.attach(sessionToken: "after-restart", root: true)
        XCTAssertEqual(engine.attach(sessionToken: "background", root: false, run: run).errorCode, "CANCELLED")
        XCTAssertEqual(engine.sessionCount, 1)
    }

    func testABackgroundSessionFromBeforeTheFirstRootRejoinsItsRun() throws {
        engine.detach()
        engine = TransportEngine(provider: provider, verdicts: HandshakeVerdicts())
        let run = engine.attach(sessionToken: "background", root: false).value as? Int
        engine.detachSession(token: "background")
        engine.attach(sessionToken: "test", root: true)
        XCTAssertNotNil(run)
        XCTAssertEqual(engine.attach(sessionToken: "background", root: false, run: run).value as? Int, run)
    }

    // MARK: - Instances

    func testDefaultIsNeverANamedInstance() throws {
        let sessions = PinnedSessions()
        // Native: TrustPin.instance(id: "default") throws invalidProjectConfig;
        // the transport neither falls back to TrustPin.default nor shares
        // its session.
        XCTAssertThrowsError(try sessions.route(instanceId: "default")) { error in
            guard case .invalidProjectConfig? = error as? TrustPinErrors else {
                return XCTFail("expected invalidProjectConfig, got \(error)")
            }
        }
        XCTAssertThrowsError(try sessions.route(instanceId: "bad id"))
        let shared = try sessions.route(instanceId: nil)
        XCTAssertEqual(shared.verdictInstanceId, "default", "the SDK reports the default instance so")
        XCTAssertTrue(try sessions.route(instanceId: "").session === shared.session)
        let named = try sessions.route(instanceId: "payments")
        XCTAssertEqual(named.verdictInstanceId, "payments")
        XCTAssertFalse(named.session === shared.session)

        let engine = TransportEngine(provider: sessions, verdicts: HandshakeVerdicts())
        engine.attach(sessionToken: "t", root: true)
        let pending = PendingReply()
        engine.start(TransportStartParams(
            sessionToken: "t", requestId: 1, instanceId: "default", method: "GET",
            url: URL(string: "https://example.com/")!, headers: [], body: nil,
            streamedBody: false, followRedirects: true, maxRedirects: 5), reply: pending.reply)
        XCTAssertEqual(pending.wait()?.errorCode, "INVALID_PROJECT_CONFIG")
        XCTAssertNil(engine.request(token: "t", 1))
    }

    // MARK: - Reason phrase (AM-243)

    func testReasonPhraseIsTheStandardOne() {
        XCTAssertEqual(TransportReasonPhrase.standard(for: 200), "OK")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 201), "Created")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 404), "Not Found")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 413), "Content Too Large")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 422), "Unprocessable Content")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 505), "HTTP Version Not Supported")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 306), "", "(Unused) in the registry")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 418), "", "(Unused) in the registry")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 299), "", "unassigned")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 104), "", "temporary registration only")
        XCTAssertEqual(TransportReasonPhrase.standard(for: 599), "", "unassigned")
    }

    /// The IANA HTTP Status Code Registry codes outside RFC 9110.
    func testReasonPhraseCoversTheIanaRegistry() {
        let registered: [Int: String] = [
            102: "Processing", 103: "Early Hints",
            207: "Multi-Status", 208: "Already Reported", 226: "IM Used",
            421: "Misdirected Request", 423: "Locked", 424: "Failed Dependency",
            425: "Too Early", 428: "Precondition Required", 429: "Too Many Requests",
            431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
            506: "Variant Also Negotiates", 507: "Insufficient Storage", 508: "Loop Detected",
            510: "Not Extended", 511: "Network Authentication Required",
        ]
        for (status, phrase) in registered {
            XCTAssertEqual(TransportReasonPhrase.standard(for: status), phrase, "\(status)")
        }
    }

    func testHeadCarriesTheStandardPhrase() throws {
        server = try LoopbackServer { conn in
            _ = conn.readHead()
            conn.write("HTTP/1.1 201 Made It\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        let id = start("http://127.0.0.1:\(server!.port)/created")
        XCTAssertEqual((head(id)?.value as? [String: Any])?["reason"] as? String, "Created")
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
        engine.head(token: "test", requestId: id, reply: pendingHead.reply)
        XCTAssertNil(pendingHead.wait(0.5), "no head yet")

        let first = PendingReply()
        engine.cancel(token: "test", requestId: id, reply: first.reply)
        XCTAssertEqual(first.wait()?.isSuccess, true)
        let second = PendingReply()
        engine.cancel(token: "test", requestId: id, reply: second.reply)
        XCTAssertEqual(second.wait()?.isSuccess, true, "a second cancel is a no-op")

        XCTAssertEqual(pendingHead.wait()?.errorCode, "CANCELLED", "the pending head fails")
        XCTAssertEqual(read(id)?.errorCode, "INVALID_ARGUMENTS", "the request is gone")
        XCTAssertNil(engine.request(token: "test", id))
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
