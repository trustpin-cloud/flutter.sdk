import Foundation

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
    /// The response buffer suspends the task above this many bytes…
    static let suspendAbove = 1024 * 1024
    /// …and resumes it below this many.
    static let resumeBelow = 256 * 1024
    /// Native timeouts are unbounded in practice: Dart enforces its own.
    static let nativeTimeout: TimeInterval = 7 * 24 * 60 * 60
}

/// The arguments of `start`.
struct TransportStartParams: Sendable {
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
/// Fails closed: once `failure` is set, no head or data is delivered, and
/// every waiting or later call gets the failure.
///
/// `@unchecked Sendable`: mutable state is guarded by `lock`; the stream
/// writes run on `writerQueue`, one at a time.
final class TransportRequest: @unchecked Sendable {

    let requestId: Int
    let sessionToken: String?
    let instanceId: String
    let startedAt: Date
    private let verdicts: HandshakeVerdicts
    private let followRedirects: Bool
    private let maxRedirects: Int
    let streamed: Bool

    private let lock = NSLock()
    private var _task: URLSessionTask?
    private var failure: TransportError?
    private var head: TransportValue?
    private var headWaiter: TransportReply?
    private var chunks: [Data] = []
    private var buffered = 0
    private var complete = false
    private var readWaiter: (max: Int, reply: TransportReply)?
    private var suspended = false
    private var resumes = 0
    private var finished = false

    // Redirects.
    private var lastURL: URL
    private var sawHttps: Bool
    private var dropCredentials = false
    private var followed = 0
    private var records: [[String: Any]] = []

    // Streamed request body.
    private let inputStream: InputStream?
    private let outputStream: OutputStream?
    private var bodyStreamGiven = false
    private var outputOpen = false
    private let writerQueue = DispatchQueue(label: "cloud.trustpin.flutter.transport.body")

    /// Called once, when the request has delivered its end (end of body or an
    /// error through `head` or `read`) or was cancelled: the engine drops it.
    var onTerminal: (@Sendable () -> Void)?

    init(params: TransportStartParams, sessionToken: String?, instanceId: String,
         verdicts: HandshakeVerdicts) {
        requestId = params.requestId
        self.sessionToken = sessionToken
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

    // MARK: Test probes

    var task: URLSessionTask? { lock.lock(); defer { lock.unlock() }; return _task }
    var bufferedBytes: Int { lock.lock(); defer { lock.unlock() }; return buffered }
    var isSuspended: Bool { lock.lock(); defer { lock.unlock() }; return suspended }
    var resumeCount: Int { lock.lock(); defer { lock.unlock() }; return resumes }

    // MARK: Lifecycle

    /// Binds the created task. Returns false when the request was cancelled
    /// or failed meanwhile: the caller must not resume the task.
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

    /// Dart's cancel, an engine detach or a hot restart.
    func cancel() {
        fail(.cancelled)
    }

    /// Records `error` (the first failure wins), cancels the task, and
    /// delivers the failure to whatever waits.
    func fail(_ error: TransportError) {
        lock.lock()
        if failure == nil { failure = error }
        let delivered = failure!
        let waiters = takeWaitersLocked()
        chunks = []
        buffered = 0
        let task = _task
        let terminal = waiters.terminal || delivered == .cancelled
        lock.unlock()

        task?.cancel()
        writerQueue.async { [self] in outputStream?.close() }
        for waiter in waiters.replies { waiter(.failure(delivered)) }
        if terminal { finish() }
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
            reply(.failure(failure))
            finish()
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
            reply(.failure(failure))
            finish()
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
            var out = Data()
            while out.count < waiter.max, !chunks.isEmpty {
                let first = chunks[0]
                let take = Swift.min(first.count, waiter.max - out.count)
                out.append(first.prefix(take))
                if take == first.count {
                    chunks.removeFirst()
                } else {
                    chunks[0] = Data(first.dropFirst(take))
                }
            }
            buffered -= out.count
            var resume: URLSessionTask?
            if suspended && buffered < TransportLimits.resumeBelow {
                suspended = false
                resumes += 1
                resume = _task
            }
            return {
                resume?.resume()
                waiter.reply(.success(TransportValue(value: out)))
            }
        }
        if complete {
            readWaiter = nil
            return { [self] in
                waiter.reply(.null)
                finish()
            }
        }
        return {}
    }

    /// Writes `chunk` to the streamed body; replies once the bound stream
    /// took every byte. Dart awaits each write, so one runs at a time.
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
            guard let outputStream else { return }
            if !outputOpen {
                outputOpen = true
                outputStream.open()
            }
            var offset = 0
            while offset < chunk.count {
                if let failure = currentFailure {
                    reply(.failure(failure))
                    return
                }
                if outputStream.streamStatus == .error || outputStream.streamStatus == .closed {
                    reply(.failure(currentFailure ?? TransportError(
                        code: ErrorCode.connectionFailed, message: "Request body stream closed")))
                    return
                }
                guard outputStream.hasSpaceAvailable else {
                    // The bound pair is full: the request body is not read faster
                    // than the network takes it. Poll, so a cancel is noticed.
                    Thread.sleep(forTimeInterval: 0.002)
                    continue
                }
                let written = chunk.withUnsafeBytes { raw in
                    outputStream.write(raw.bindMemory(to: UInt8.self).baseAddress! + offset,
                                       maxLength: chunk.count - offset)
                }
                if written < 0 {
                    reply(.failure(currentFailure ?? TransportError(
                        code: ErrorCode.connectionFailed, message: "Request body stream failed")))
                    return
                }
                offset += written
            }
            reply(.null)
        }
    }

    /// Ends the streamed body.
    func finishBody(_ reply: @escaping TransportReply) {
        guard streamed, outputStream != nil else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "not a streamed body")))
            return
        }
        writerQueue.async { [self] in
            guard let outputStream else { return }
            if let failure = currentFailure {
                reply(.failure(failure))
                return
            }
            if !outputOpen {
                outputOpen = true
                outputStream.open()
            }
            outputStream.close()
            reply(.null)
        }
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
            "reason": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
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

    func receive(data: Data, task: URLSessionTask) {
        lock.lock()
        guard failure == nil else {
            lock.unlock()
            return
        }
        chunks.append(data)
        buffered += data.count
        if buffered > TransportLimits.suspendAbove && !suspended {
            suspended = true
            task.suspend()
        }
        let served = serveReadLocked()
        lock.unlock()
        served()
    }

    func complete(error: Error?, task: URLSessionTask) {
        if let error {
            let host = task.currentRequest?.url?.host ?? lastURL.host
            fail(TransportErrors.classify(error, verdicts: verdicts, instanceId: instanceId,
                                          host: host, taskStart: startedAt))
            return
        }
        lock.lock()
        guard failure == nil else {
            lock.unlock()
            return
        }
        guard head != nil else {
            lock.unlock()
            fail(TransportError(code: ErrorCode.connectionFailed, message: "No response"))
            return
        }
        complete = true
        let served = serveReadLocked()
        lock.unlock()
        served()
    }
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
