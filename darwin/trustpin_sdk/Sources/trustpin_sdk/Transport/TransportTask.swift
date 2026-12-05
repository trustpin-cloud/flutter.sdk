import Foundation
import os

// One request of the native HTTP transport (plan 1.2 and 1.3, AM-229).

/// A transport failure: the code Dart maps, and a message that never holds
/// headers, bodies or URLs.
struct TransportError: Error, Sendable, Equatable {
    let code: String
    let message: String

    static let cancelled = TransportError(code: ErrorCode.cancelled, message: "Request cancelled")
}

/// A reply value for the Flutter codec (`nil`, a map, `Data`).
/// `@unchecked Sendable`: built once and only read afterwards.
struct TransportValue: @unchecked Sendable {
    let value: Any?
}

enum TransportResult: Sendable {
    case success(TransportValue)
    case failure(TransportError)

    static let null = TransportResult.success(TransportValue(value: nil))
}

/// Called exactly once per transport call, from any thread.
typealias TransportReply = @Sendable (TransportResult) -> Void

enum TransportLimits {
    /// Largest inline (buffered) request body Dart sends with `start`.
    static let inlineBodyMax = 4 * 1024 * 1024
    /// Largest `write` chunk.
    static let chunkMax = 64 * 1024
    /// Default and largest `read` size.
    static let readMax = 64 * 1024
    /// Buffer of the bound stream pair carrying a streamed request body.
    static let streamBuffer = 256 * 1024
    /// The response buffer: the most a request holds that Dart has not read.
    /// Full, the request stops taking bytes from URLSession, which then
    /// stops reading from the network (a power of two)…
    static let receiveWindow = 1024 * 1024
    /// …until Dart's reads bring it below this many.
    static let resumeBelow = 256 * 1024
    /// The longest a received response byte waits before reads can take it
    /// (fewer than `readMax` bytes arrived and the body goes on).
    static let publishDelay: DispatchTimeInterval = .milliseconds(2)
    /// Native timeouts are unbounded in practice: Dart enforces its own.
    static let nativeTimeout: TimeInterval = 7 * 24 * 60 * 60
}

/// The arguments of `start`.
struct TransportStartParams: Sendable {
    let sessionToken: String
    let requestId: Int
    let instanceId: String?
    let method: String
    let url: URL
    /// Flat `[name, value, name, value, ...]`, repeats kept in order.
    let headers: [String]
    let body: Data?
    let streamedBody: Bool
    let followRedirects: Bool
    let maxRedirects: Int
}

/// One request: its task, its response head, its response buffer and, for a
/// streamed body, its request body stream.
///
/// The response body is pulled from `URLSession.AsyncBytes` into a ring of
/// `TransportLimits.receiveWindow` bytes, and only while the ring has room:
/// URLSession's own flow control then holds the rest in the network. A data
/// task's delegate cannot do this: `suspend()` does not stop the bytes
/// URLSession has already read, and on a fast link it reads the whole body
/// ahead of its delegate (about 150 MiB of a 200 MB body was measured).
///
/// Fails closed: once `failure` is set, no head or data is delivered, and
/// every waiting or later call gets the failure.
///
/// `@unchecked Sendable`: mutable state is guarded by `lock`; the body
/// stream state (`pendingWrite`, `outputOpen`, `outputClosed`) is touched
/// only on `writerQueue`.
final class TransportRequest: @unchecked Sendable {

    let requestId: Int
    let sessionToken: String
    let instanceId: String
    let startedAt: Date
    private let verdicts: HandshakeVerdicts
    private let followRedirects: Bool
    private let maxRedirects: Int
    let streamed: Bool

    private let lock = UnfairLock()
    private var _task: URLSessionTask?
    private var pump: Task<Void, Never>?
    private var failure: TransportError?
    /// `failure != nil`.
    private var failed = false
    private var head: TransportValue?
    private var headWaiter: TransportReply?
    /// The response buffer: `buffered` readable bytes from `ringStart`,
    /// then `pending` bytes not yet readable, wrapping.
    private let ring = UnsafeMutablePointer<UInt8>.allocate(capacity: TransportLimits.receiveWindow)
    private var ringStart = 0
    private var buffered = 0
    private var pending = 0
    /// A `flush` is scheduled for the unpublished bytes of `flushGeneration`.
    private var flushArmed = false
    private var flushGeneration = 0
    private var peakBuffered = 0
    private var complete = false
    private var readWaiter: (max: Int, reply: TransportReply)?
    /// The pump waits for room in the ring.
    private var spaceWaiter: CheckedContinuation<Bool, Never>?
    private var suspended = false
    private var resumes = 0
    private var finished = false

    // Redirects.
    private var lastURL: URL
    private var sawHttps: Bool
    private var dropCredentials = false
    private var followed = 0
    private var records: [[String: Any]] = []

    // Streamed request body. The output stream is scheduled on
    // `writerQueue`: a write that does not fit waits for the stream's
    // `hasSpaceAvailable` event, holding no thread, and a cancel reaches it
    // at once.
    private let inputStream: InputStream?
    private let outputStream: OutputStream?
    private var bodyStreamGiven = false
    private var outputOpen = false
    /// The body stream was closed (failure, cancel, completed response): it
    /// is never opened or scheduled again.
    private var outputClosed = false
    private var pendingWrite: (data: Data, offset: Int, reply: TransportReply)?
    private var streamEvents: BodyStreamEvents?
    private let writerQueue = DispatchQueue(label: "cloud.trustpin.flutter.transport.body")

    /// Called once, just before the request delivers its end (end of body or
    /// an error through `head` or `read`), or when it was cancelled: the
    /// engine drops it, so Dart never hears of an end still in the table.
    var onTerminal: (@Sendable () -> Void)?

    init(params: TransportStartParams, instanceId: String, verdicts: HandshakeVerdicts) {
        requestId = params.requestId
        sessionToken = params.sessionToken
        self.instanceId = instanceId
        self.verdicts = verdicts
        followRedirects = params.followRedirects
        maxRedirects = params.maxRedirects
        streamed = params.streamedBody
        lastURL = params.url
        sawHttps = params.url.scheme?.lowercased() == "https"
        startedAt = Date()
        if params.streamedBody {
            var input: InputStream?
            var output: OutputStream?
            Stream.getBoundStreams(withBufferSize: TransportLimits.streamBuffer,
                                   inputStream: &input, outputStream: &output)
            inputStream = input
            outputStream = output
        } else {
            inputStream = nil
            outputStream = nil
        }
    }

    deinit {
        ring.deallocate()
    }

    // MARK: Test probes

    var task: URLSessionTask? { lock.lock(); defer { lock.unlock() }; return _task }
    var bufferedBytes: Int { lock.lock(); defer { lock.unlock() }; return buffered }
    /// The most the response buffer ever held.
    var peakBufferedBytes: Int { lock.lock(); defer { lock.unlock() }; return peakBuffered }
    var isSuspended: Bool { lock.lock(); defer { lock.unlock() }; return suspended }
    var resumeCount: Int { lock.lock(); defer { lock.unlock() }; return resumes }

    /// Whether the streamed body's output stream was ever opened (tests).
    var bodyStreamOpened: Bool { writerQueue.sync { outputOpen } }
    /// The streamed body's output stream status (tests).
    var bodyStreamStatus: Stream.Status { writerQueue.sync { outputStream?.streamStatus ?? .notOpen } }

    /// Whether the body writer runs new work within `timeout` (tests).
    func writerResponds(within timeout: TimeInterval) -> Bool {
        let ran = DispatchSemaphore(value: 0)
        writerQueue.async { ran.signal() }
        return ran.wait(timeout: .now() + timeout) == .success
    }

    // MARK: Lifecycle

    /// Binds the task (when URLSession created it, and again with the
    /// response). Returns false, and cancels it, when the request was
    /// cancelled or failed meanwhile.
    func bind(_ task: URLSessionTask) -> Bool {
        lock.lock()
        guard failure == nil else {
            lock.unlock()
            task.cancel()
            return false
        }
        _task = task
        lock.unlock()
        return true
    }

    /// Sends `request` and pulls its response. Returns false when the request
    /// was cancelled or failed before.
    func run(session: URLSession, request: URLRequest, delegate: TransportTaskDelegateBox) -> Bool {
        lock.lock()
        guard failure == nil else {
            lock.unlock()
            return false
        }
        pump = Task { [self] in
            await pull(session: session, request: request, delegate: delegate)
        }
        lock.unlock()
        return true
    }

    private func pull(session: URLSession, request: URLRequest, delegate: TransportTaskDelegateBox) async {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: delegate.delegate)
        } catch {
            failFromURLSession(error)
            return
        }
        guard bind(bytes.task), receive(response: response) else {
            bytes.task.cancel()
            return
        }
        var iterator = bytes.makeAsyncIterator()
        do {
            while let byte = try await iterator.next() {
                switch append(byte) {
                case .stored:
                    continue
                case .failed:
                    return
                case .full:
                    guard await waitForSpace(), append(byte) == .stored else { return }
                }
            }
        } catch {
            failFromURLSession(error)
            return
        }
        completeBody()
    }

    private enum Appended { case stored, full, failed }

    /// Puts one response byte in the ring, after the readable bytes and not
    /// yet readable itself. The unpublished bytes become readable when they
    /// reach `readMax`, when the ring is full, at the end of the body, or
    /// `publishDelay` after the first of them arrived (`flush`), whichever
    /// comes first: no byte waits for the network to send more. `.full`:
    /// nothing stored, the ring has no room (what it held is published);
    /// `.failed`: the request failed.
    ///
    /// One lock per byte: `flush` runs on another thread while the pump may
    /// be waiting for the network, so the count of unpublished bytes is
    /// shared. Public API only: how many bytes the iterator holds is not.
    private func append(_ byte: UInt8) -> Appended {
        lock.lock()
        if failed {
            lock.unlock()
            return .failed
        }
        let window = TransportLimits.receiveWindow
        let held = buffered + pending
        if held == window {
            let served = publishLocked()
            lock.unlock()
            served()
            return .full
        }
        ring[(ringStart + held) & (window - 1)] = byte
        pending += 1
        if pending >= TransportLimits.readMax {
            let served = publishLocked()
            lock.unlock()
            served()
            return .stored
        }
        guard !flushArmed else {
            lock.unlock()
            return .stored
        }
        flushArmed = true
        flushGeneration &+= 1
        let generation = flushGeneration
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + TransportLimits.publishDelay) { [weak self] in
            self?.flush(generation)
        }
        return .stored
    }

    /// The publish deadline of the unpublished bytes of `generation` passed.
    private func flush(_ generation: Int) {
        lock.lock()
        guard !failed, flushArmed, flushGeneration == generation else {
            lock.unlock()
            return
        }
        let served = publishLocked()
        lock.unlock()
        served()
    }

    /// Makes the unpublished bytes readable; returns the read to answer
    /// outside the lock.
    private func publishLocked() -> () -> Void {
        flushArmed = false
        guard pending > 0 else { return {} }
        buffered += pending
        pending = 0
        if buffered > peakBuffered { peakBuffered = buffered }
        return serveReadLocked()
    }

    /// Waits until reads made room in the ring (true) or the request failed
    /// (false).
    private func waitForSpace() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if failed {
                lock.unlock()
                continuation.resume(returning: false)
                return
            }
            if buffered + pending < TransportLimits.receiveWindow {
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            suspended = true
            spaceWaiter = continuation
            lock.unlock()
        }
    }

    private func failFromURLSession(_ error: Error) {
        lock.lock()
        let host = _task?.currentRequest?.url?.host ?? lastURL.host
        lock.unlock()
        fail(TransportErrors.classify(error, verdicts: verdicts, instanceId: instanceId,
                                      host: host, taskStart: startedAt))
    }

    /// Dart's cancel, an engine detach or a hot restart.
    func cancel() {
        fail(.cancelled)
    }

    /// Records `error` (the first failure wins), cancels the task, and
    /// delivers the failure to whatever waits.
    func fail(_ error: TransportError) {
        lock.lock()
        if failure == nil { failure = error }
        failed = true
        let delivered = failure!
        let waiters = takeWaitersLocked()
        ringStart = 0
        buffered = 0
        pending = 0
        flushArmed = false
        let task = _task
        let pump = self.pump
        let space = spaceWaiter
        spaceWaiter = nil
        let terminal = waiters.terminal || delivered == .cancelled
        lock.unlock()

        task?.cancel()
        pump?.cancel()
        space?.resume(returning: false)
        writerQueue.async { [self] in
            closeOutput()
            if let pending = pendingWrite {
                pendingWrite = nil
                pending.reply(.failure(delivered))
            }
        }
        // Out of the table before Dart hears of the end (its next call may
        // be a session detach).
        if terminal { finish() }
        for waiter in waiters.replies { waiter(.failure(delivered)) }
    }

    private func takeWaitersLocked() -> (replies: [TransportReply], terminal: Bool) {
        var replies: [TransportReply] = []
        if let headWaiter { replies.append(headWaiter) }
        if let readWaiter { replies.append(readWaiter.reply) }
        headWaiter = nil
        readWaiter = nil
        return (replies, !replies.isEmpty)
    }

    private func finish() {
        lock.lock()
        let already = finished
        finished = true
        let callback = onTerminal
        onTerminal = nil
        lock.unlock()
        if !already { callback?() }
    }

    // MARK: Calls from Dart

    func requestHead(_ reply: @escaping TransportReply) {
        lock.lock()
        if let failure {
            lock.unlock()
            finish()
            reply(.failure(failure))
            return
        }
        if let head {
            lock.unlock()
            reply(.success(head))
            return
        }
        if headWaiter != nil {
            lock.unlock()
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "head already pending")))
            return
        }
        headWaiter = reply
        lock.unlock()
    }

    func read(max: Int, _ reply: @escaping TransportReply) {
        let max = Swift.max(1, Swift.min(max, TransportLimits.readMax))
        lock.lock()
        if let failure {
            lock.unlock()
            finish()
            reply(.failure(failure))
            return
        }
        if readWaiter != nil {
            lock.unlock()
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "read already pending")))
            return
        }
        readWaiter = (max, reply)
        let served = serveReadLocked()
        lock.unlock()
        served()
    }

    /// Serves the pending read from the buffer, or with the end of body.
    /// Returns the work to run outside the lock.
    private func serveReadLocked() -> () -> Void {
        guard let waiter = readWaiter, head != nil else { return {} }
        if buffered > 0 {
            readWaiter = nil
            let take = Swift.min(buffered, waiter.max)
            let first = Swift.min(take, TransportLimits.receiveWindow - ringStart)
            var out = Data(bytes: ring + ringStart, count: first)
            if take > first { out.append(ring, count: take - first) }
            ringStart = (ringStart + take) & (TransportLimits.receiveWindow - 1)
            buffered -= take
            if buffered == 0 && pending == 0 { ringStart = 0 }
            var resume: CheckedContinuation<Bool, Never>?
            if suspended && buffered < TransportLimits.resumeBelow {
                suspended = false
                resumes += 1
                resume = spaceWaiter
                spaceWaiter = nil
            }
            return {
                resume?.resume(returning: true)
                waiter.reply(.success(TransportValue(value: out)))
            }
        }
        if complete {
            readWaiter = nil
            return { [self] in
                finish()
                waiter.reply(.null)
            }
        }
        return {}
    }

    /// Writes `chunk` to the streamed body; replies once the bound stream
    /// took every byte. Dart awaits each write, so one runs at a time. A
    /// chunk that does not fit waits for the stream's space event: no thread
    /// is held and no polling runs while the network is slower than Dart.
    func write(_ chunk: Data, _ reply: @escaping TransportReply) {
        guard streamed, outputStream != nil else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "not a streamed body")))
            return
        }
        if let failure = currentFailure {
            reply(.failure(failure))
            return
        }
        writerQueue.async { [self] in
            // A failure or the response's end may have closed the body since.
            if outputClosed || currentFailure != nil {
                reply(.failure(currentFailure ?? Self.bodyNotAccepted))
                return
            }
            guard pendingWrite == nil else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "write already pending")))
                return
            }
            openOutputIfNeeded()
            pendingWrite = (chunk, 0, reply)
            pumpWrite()
        }
    }

    /// Ends the streamed body.
    func finishBody(_ reply: @escaping TransportReply) {
        guard streamed, outputStream != nil else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "not a streamed body")))
            return
        }
        writerQueue.async { [self] in
            if let failure = currentFailure {
                reply(.failure(failure))
                return
            }
            if outputClosed {
                // The response is complete: nothing more to send.
                reply(.null)
                return
            }
            guard pendingWrite == nil else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "write still pending")))
                return
            }
            openOutputIfNeeded()
            closeOutput()
            reply(.null)
        }
    }

    // MARK: Body stream (on `writerQueue` only)

    /// Opens the output stream with its events delivered on `writerQueue`.
    private func openOutputIfNeeded() {
        guard !outputOpen, !outputClosed, let outputStream else { return }
        outputOpen = true
        let events = BodyStreamEvents { [weak self] event in self?.handle(event) }
        streamEvents = events
        outputStream.delegate = events
        CFWriteStreamSetDispatchQueue(outputStream as CFWriteStream, writerQueue)
        outputStream.open()
    }

    private func closeOutput() {
        guard let outputStream, !outputClosed else { return }
        outputClosed = true
        if outputOpen {
            outputStream.delegate = nil
            CFWriteStreamSetDispatchQueue(outputStream as CFWriteStream, nil)
        }
        streamEvents = nil
        outputStream.close()
    }

    private func handle(_ event: Stream.Event) {
        if event.contains(.errorOccurred) || event.contains(.endEncountered) {
            failPendingWrite(message: "Request body stream closed")
        } else if event.contains(.hasSpaceAvailable) {
            pumpWrite()
        }
    }

    /// Writes as much of the pending chunk as the stream takes now; replies
    /// when all of it was taken. Otherwise the next space event resumes it.
    private func pumpWrite() {
        guard let pending = pendingWrite, let outputStream else { return }
        if let failure = currentFailure {
            pendingWrite = nil
            pending.reply(.failure(failure))
            return
        }
        if outputStream.streamStatus == .error || outputStream.streamStatus == .closed {
            failPendingWrite(message: "Request body stream closed")
            return
        }
        var offset = pending.offset
        let data = pending.data
        while offset < data.count, outputStream.hasSpaceAvailable {
            let written = data.withUnsafeBytes { raw in
                outputStream.write(raw.bindMemory(to: UInt8.self).baseAddress! + offset,
                                   maxLength: data.count - offset)
            }
            if written < 0 {
                failPendingWrite(message: "Request body stream failed")
                return
            }
            if written == 0 { break }
            offset += written
        }
        if offset >= data.count {
            pendingWrite = nil
            pending.reply(.null)
        } else {
            pendingWrite = (data, offset, pending.reply)
        }
    }

    static let bodyNotAccepted = TransportError(code: ErrorCode.connectionFailed,
                                                message: "The request body was not accepted")

    private func failPendingWrite(message: String) {
        guard let pending = pendingWrite else { return }
        pendingWrite = nil
        pending.reply(.failure(currentFailure ?? TransportError(code: ErrorCode.connectionFailed,
                                                                message: message)))
    }

    private var currentFailure: TransportError? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    // MARK: Calls from the session delegate

    /// `urlSession(_:task:needNewBodyStream:)`: the body stream is handed out
    /// once. A second request for it (a 307 or 308 redirect, a retry) cannot
    /// be served, because the bytes are gone: the task fails with
    /// `BODY_NOT_REPLAYABLE`.
    func bodyStream() -> InputStream? {
        lock.lock()
        guard streamed, failure == nil, !bodyStreamGiven else {
            let replay = streamed && bodyStreamGiven && failure == nil
            lock.unlock()
            if replay {
                fail(TransportError(code: ErrorCode.bodyNotReplayable,
                                    message: "The streamed request body cannot be sent again"))
            }
            return nil
        }
        bodyStreamGiven = true
        lock.unlock()
        return inputStream
    }

    /// The redirect policy. Returns the request to follow, or nil to stop:
    /// with `failed` set, the request failed and the task is cancelled (the
    /// redirect response never reaches Dart); without it, the 3xx response is
    /// delivered as the response (`followRedirects` false).
    func redirect(response: HTTPURLResponse, proposed: URLRequest) -> (next: URLRequest?, failed: Bool) {
        lock.lock()
        if failure != nil {
            lock.unlock()
            return (nil, true)
        }
        guard followRedirects else {
            lock.unlock()
            return (nil, false)
        }
        guard let next = proposed.url, let scheme = next.scheme?.lowercased() else {
            lock.unlock()
            fail(TransportError(code: ErrorCode.connectionFailed, message: "Invalid redirect location"))
            return (nil, true)
        }
        if sawHttps && scheme == "http" {
            lock.unlock()
            // Refused before anything is sent to the http URL.
            fail(TransportError(code: ErrorCode.insecureRedirect,
                                message: "Redirect from https to http refused"))
            return (nil, true)
        }
        followed += 1
        if followed > maxRedirects {
            lock.unlock()
            fail(TransportError(code: ErrorCode.redirectLimit, message: "Redirect limit exceeded"))
            return (nil, true)
        }
        if !Self.isSameOriginOrSubdomain(next, of: lastURL) {
            dropCredentials = true
        }
        var request = proposed
        if dropCredentials {
            for name in ["Authorization", "Cookie", "Cookie2"] {
                request.setValue(nil, forHTTPHeaderField: name)
            }
        }
        records.append([
            "status": response.statusCode,
            "method": request.httpMethod ?? "GET",
            "url": next.absoluteString,
        ])
        lastURL = next
        if scheme == "https" { sawHttps = true }
        lock.unlock()
        return (request, false)
    }

    /// `dart:io`'s rule, as the 7.x integrations used: credentials go only to
    /// the same scheme and port on the same host or a subdomain of it.
    static func isSameOriginOrSubdomain(_ next: URL, of previous: URL) -> Bool {
        guard let nextHost = next.host?.lowercased(), let host = previous.host?.lowercased(),
              next.scheme?.lowercased() == previous.scheme?.lowercased(),
              effectivePort(next) == effectivePort(previous) else { return false }
        return nextHost == host || nextHost.hasSuffix("." + host)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// The response head arrived. Returns false when the task must not go on.
    func receive(response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else {
            fail(TransportError(code: ErrorCode.connectionFailed, message: "Not an HTTP response"))
            return false
        }
        let headers = TransportHeaders.flatten(http)
        lock.lock()
        guard failure == nil else {
            lock.unlock()
            return false
        }
        let value = TransportValue(value: [
            "status": http.statusCode,
            "reason": TransportReasonPhrase.standard(for: http.statusCode),
            "headers": headers.flat,
            "url": (http.url ?? lastURL).absoluteString,
            "redirects": records,
            "contentLength": headers.decoded ? -1 : Int(http.expectedContentLength),
        ] as [String: Any])
        head = value
        let waiter = headWaiter
        headWaiter = nil
        lock.unlock()
        waiter?(.success(value))
        return true
    }

    /// The whole body is in the ring (internal for tests).
    func completeBody() {
        lock.lock()
        guard failure == nil else {
            lock.unlock()
            return
        }
        flushArmed = false
        buffered += pending
        pending = 0
        if buffered > peakBuffered { peakBuffered = buffered }
        complete = true
        let served = serveReadLocked()
        lock.unlock()
        if streamed {
            // The response is complete: the rest of the body is not wanted.
            // Close the stream and answer a waiting write, as Android's pipe
            // cancel does.
            writerQueue.async { [self] in
                closeOutput()
                failPendingWrite(message: Self.bodyNotAccepted.message)
            }
        }
        served()
    }
}

/// `os_unfair_lock`: the response path takes it once per published batch.
/// `@unchecked Sendable`: the lock is the synchronisation.
final class UnfairLock: @unchecked Sendable {
    private let raw: os_unfair_lock_t

    init() {
        raw = os_unfair_lock_t.allocate(capacity: 1)
        raw.initialize(to: os_unfair_lock())
    }

    deinit {
        raw.deinitialize(count: 1)
        raw.deallocate()
    }

    @inline(__always) func lock() { os_unfair_lock_lock(raw) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(raw) }
}

/// The reason phrase reported on Apple platforms (AM-243). URLSession does
/// not expose the server's phrase, so the head carries the standard phrase
/// for the status code, as the IANA HTTP Status Code Registry lists it
/// (RFC 9110 and the other RFCs it references): not the server's. Codes the
/// registry does not assign, its "(Unused)" 306 and 418, and temporary
/// registrations have the empty phrase.
enum TransportReasonPhrase {
    static func standard(for status: Int) -> String {
        phrases[status] ?? ""
    }

    /// The IANA HTTP Status Code Registry (last updated 2025-09-15):
    /// RFC 9110 section 15, plus the codes of RFC 2518, 8297, 4918, 5842,
    /// 3229, 8470, 6585, 7725, 2295 and 2774.
    private static let phrases: [Int: String] = [
        100: "Continue",
        101: "Switching Protocols",
        102: "Processing", // RFC 2518
        103: "Early Hints", // RFC 8297
        200: "OK",
        201: "Created",
        202: "Accepted",
        203: "Non-Authoritative Information",
        204: "No Content",
        205: "Reset Content",
        206: "Partial Content",
        207: "Multi-Status", // RFC 4918
        208: "Already Reported", // RFC 5842
        226: "IM Used", // RFC 3229
        300: "Multiple Choices",
        301: "Moved Permanently",
        302: "Found",
        303: "See Other",
        304: "Not Modified",
        305: "Use Proxy",
        307: "Temporary Redirect",
        308: "Permanent Redirect",
        400: "Bad Request",
        401: "Unauthorized",
        402: "Payment Required",
        403: "Forbidden",
        404: "Not Found",
        405: "Method Not Allowed",
        406: "Not Acceptable",
        407: "Proxy Authentication Required",
        408: "Request Timeout",
        409: "Conflict",
        410: "Gone",
        411: "Length Required",
        412: "Precondition Failed",
        413: "Content Too Large",
        414: "URI Too Long",
        415: "Unsupported Media Type",
        416: "Range Not Satisfiable",
        417: "Expectation Failed",
        421: "Misdirected Request",
        422: "Unprocessable Content",
        423: "Locked", // RFC 4918
        424: "Failed Dependency", // RFC 4918
        425: "Too Early", // RFC 8470
        426: "Upgrade Required",
        428: "Precondition Required", // RFC 6585
        429: "Too Many Requests", // RFC 6585
        431: "Request Header Fields Too Large", // RFC 6585
        451: "Unavailable For Legal Reasons", // RFC 7725
        500: "Internal Server Error",
        501: "Not Implemented",
        502: "Bad Gateway",
        503: "Service Unavailable",
        504: "Gateway Timeout",
        505: "HTTP Version Not Supported",
        506: "Variant Also Negotiates", // RFC 2295
        507: "Insufficient Storage", // RFC 4918
        508: "Loop Detected", // RFC 5842
        510: "Not Extended", // RFC 2774 (obsoleted, still registered)
        511: "Network Authentication Required", // RFC 6585
    ]
}

/// Response header conversion.
enum TransportHeaders {

    /// The head's headers as a flat `[name, value, ...]` list. `Set-Cookie`,
    /// which URLSession folds, is split again; when URLSession decoded the
    /// body, `Content-Encoding` and `Content-Length` are left out.
    static func flatten(_ response: HTTPURLResponse) -> (flat: [String], decoded: Bool) {
        var decoded = false
        if let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespaces).lowercased(),
           !encoding.isEmpty, encoding != "identity" {
            decoded = true
        }
        var flat: [String] = []
        for (key, value) in response.allHeaderFields {
            guard let name = key as? String else { continue }
            let text = (value as? String) ?? "\(value)"
            let lower = name.lowercased()
            if decoded && (lower == "content-encoding" || lower == "content-length") {
                continue
            }
            switch lower {
            case "set-cookie":
                for cookie in splitSetCookie(text) {
                    flat.append(name)
                    flat.append(cookie)
                }
            default:
                flat.append(name)
                flat.append(text)
            }
        }
        return (flat, decoded)
    }

    /// Splits a folded `Set-Cookie` value: on a comma followed by a
    /// `name=` pair, so the comma inside an `Expires` date stays (the rule
    /// `cupertino_http` uses).
    static func splitSetCookie(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var index = value.startIndex
        while index < value.endIndex {
            let character = value[index]
            if character == ",", startsCookie(value[value.index(after: index)...]) {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
            index = value.index(after: index)
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || parts.isEmpty { parts.append(last) }
        return parts
    }

    /// Whether `rest` starts (after spaces) with a cookie name and `=`.
    private static func startsCookie(_ rest: Substring) -> Bool {
        let trimmed = rest.drop(while: { $0 == " " || $0 == "\t" })
        guard let equals = trimmed.firstIndex(of: "=") else { return false }
        let name = trimmed[trimmed.startIndex..<equals]
        return !name.isEmpty && !name.contains(where: { ";, \t".contains($0) })
    }
}

/// URL error classification.
enum TransportErrors {

    /// The URL errors a refused server-trust challenge can surface as. A
    /// cancellation Dart asked for never gets here (the request failed with
    /// `CANCELLED` first), so a cancellation here is the pinning delegate's
    /// `.cancelAuthenticationChallenge`.
    private static let refusalCodes: Set<Int> = [
        NSURLErrorCancelled,
        NSURLErrorSecureConnectionFailed,
        NSURLErrorServerCertificateHasBadDate,
        NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid,
        NSURLErrorClientCertificateRejected,
        NSURLErrorClientCertificateRequired,
    ]

    static func classify(_ error: Error, verdicts: HandshakeVerdicts, instanceId: String,
                         host: String?, taskStart: Date) -> TransportError {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return TransportError(code: ErrorCode.connectionFailed,
                                  message: "Connection failed (\(nsError.domain) \(nsError.code))")
        }
        if refusalCodes.contains(nsError.code) {
            let code = host.map { verdicts.code(instanceId: instanceId, host: $0, taskStart: taskStart) }
                ?? ErrorCode.handshakeRejected
            return TransportError(code: code, message: "TrustPin refused the server")
        }
        return TransportError(code: ErrorCode.connectionFailed,
                              message: "Connection failed (NSURLErrorDomain \(nsError.code))")
    }
}

/// The output stream's delegate: forwards its events (delivered on the
/// request's writer queue) without retaining the request.
private final class BodyStreamEvents: NSObject, StreamDelegate {
    private let onEvent: (Stream.Event) -> Void

    init(_ onEvent: @escaping (Stream.Event) -> Void) {
        self.onEvent = onEvent
    }

    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        onEvent(eventCode)
    }
}
