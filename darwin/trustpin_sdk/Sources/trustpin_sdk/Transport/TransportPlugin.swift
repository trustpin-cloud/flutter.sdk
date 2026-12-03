#if canImport(Flutter)
@preconcurrency import Flutter
#elseif canImport(FlutterMacOS)
@preconcurrency import FlutterMacOS
#endif
import Foundation
import TrustPinKit

/// The transport channel's names. Keep in sync with the Dart side.
enum TransportMethod {
    static let attach = "attach"
    static let detach = "detach"
    static let start = "start"
    static let write = "write"
    static let finish = "finish"
    static let head = "head"
    static let read = "read"
    static let cancel = "cancel"
}

enum TransportArg {
    static let sessionToken = "sessionToken"
    static let root = "root"
    static let run = "run"
    static let requestId = "requestId"
    static let instanceId = "instanceId"
    static let method = "method"
    static let url = "url"
    static let headers = "headers"
    static let body = "body"
    static let streamedBody = "streamedBody"
    static let followRedirects = "followRedirects"
    static let maxRedirects = "maxRedirects"
    static let chunk = "chunk"
    static let max = "max"
}

/// A request's key: the Dart session (one per isolate) and the id that
/// session allocated. Two isolates on one engine never share a key.
struct TransportKey: Hashable, Sendable {
    let token: String
    let id: Int
}

/// One engine's request table (plan 1.2, "Protocol"), keyed by
/// (session token, request id).
///
/// - A call whose key is not in the table fails with `INVALID_ARGUMENTS` and
///   touches nothing; `cancel` succeeds (idempotent).
/// - A request leaves the table when it delivered its end of body or an
///   error through `head` or `read`, or was cancelled.
/// - `attach` registers a session and answers its run (a number that grows
///   with each hot restart). A background isolate's attach cancels nothing.
///   A root isolate's attach with a new token is a hot restart: the requests
///   of every session of the previous run (its root and the background
///   sessions attached while it was root) are cancelled, and those tokens can
///   start nothing more. Background sessions attached before the first root
///   attach belong to the new run. Limit (debug only): a background isolate
///   attaching after a hot restart but before the new root isolate's first
///   request counts as the previous run's.
/// - A background isolate's session `detach` (sent when it has no request
///   left) drops the session from the table, so isolates that come and go do
///   not grow it. Only a session without a request in the table is dropped,
///   never the root's, and nothing is cancelled. The isolate's next request
///   attaches again with the run it was given; a run that is not the current
///   one (a hot restart happened meanwhile) is answered `CANCELLED`.
/// - After `detach` the table is closed: a late `start` is answered
///   `CANCELLED` and adds nothing.
///
/// `@unchecked Sendable`: the table is guarded by `lock`.
final class TransportEngine: @unchecked Sendable {

    private let provider: any TransportSessionProvider
    private let verdicts: HandshakeVerdicts
    private let lock = NSLock()
    /// Attached tokens, each with its run.
    private var sessions: [String: Int] = [:]
    private var rootToken: String?
    /// The current run: 0 before the first root attach, then one more per hot restart.
    private var run = 0
    /// The run a background session joins now: before any root, the first root's.
    private var joinRun: Int { Swift.max(run, 1) }
    private var closed = false
    private var requests: [TransportKey: TransportRequest] = [:]

    init(provider: any TransportSessionProvider, verdicts: HandshakeVerdicts = .shared) {
        self.provider = provider
        self.verdicts = verdicts
    }

    /// A Dart isolate attached; answers the session's run. Only a root
    /// attach with a new token (a hot restart) cancels anything: the previous
    /// run's requests. `priorRun` is the run a background session was given
    /// before its detach.
    @discardableResult
    func attach(sessionToken token: String, root: Bool, run priorRun: Int? = nil) -> TransportResult {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return .null
        }
        guard root else {
            if sessions[token] == nil {
                if let priorRun, priorRun != joinRun {
                    lock.unlock()
                    return .failure(TransportError(code: ErrorCode.cancelled,
                                                   message: "The session belongs to an earlier run"))
                }
                sessions[token] = joinRun
            }
            let answer = sessions[token]!
            lock.unlock()
            return .success(TransportValue(value: answer))
        }
        guard token != rootToken else {
            let answer = run
            lock.unlock()
            return .success(TransportValue(value: answer))
        }
        let first = rootToken == nil
        rootToken = token
        run += 1
        let current = run
        sessions[token] = current
        var stale: [TransportRequest] = []
        // Background sessions attached before the first root have this run.
        if !first {
            let staleTokens = Set(sessions.filter { $0.value < current }.map(\.key))
            for staleToken in staleTokens { sessions[staleToken] = nil }
            for (key, request) in requests where staleTokens.contains(key.token) {
                requests[key] = nil
                stale.append(request)
            }
        }
        lock.unlock()
        for request in stale { request.cancel() }
        return .success(TransportValue(value: current))
    }

    /// Drops an idle background session from the table; cancels nothing.
    func detachSession(token: String) {
        lock.lock()
        if token != rootToken, !requests.keys.contains(where: { $0.token == token }) {
            sessions[token] = nil
        }
        lock.unlock()
    }

    /// Attached sessions (tests).
    var sessionCount: Int { lock.lock(); defer { lock.unlock() }; return sessions.count }

    /// The engine went away: the table closes and every request is cancelled.
    func detach() {
        lock.lock()
        closed = true
        sessions = [:]
        let all = Array(requests.values)
        requests = [:]
        lock.unlock()
        for request in all { request.cancel() }
    }

    func request(token: String, _ id: Int) -> TransportRequest? {
        lock.lock()
        defer { lock.unlock() }
        return requests[TransportKey(token: token, id: id)]
    }

    private func remove(_ request: TransportRequest) {
        let key = TransportKey(token: request.sessionToken, id: request.requestId)
        lock.lock()
        if requests[key] === request { requests[key] = nil }
        lock.unlock()
    }

    /// Why `key` cannot start now, or nil. Call with `lock` held.
    private func admissionLocked(_ key: TransportKey) -> TransportError? {
        if closed { return TransportError(code: ErrorCode.cancelled, message: "The engine is detached") }
        if sessions[key.token] == nil {
            return TransportError(code: ErrorCode.invalidArguments, message: "The session is not attached")
        }
        if requests[key] != nil {
            return TransportError(code: ErrorCode.invalidArguments, message: "requestId in use")
        }
        return nil
    }

    func start(_ params: TransportStartParams, reply: @escaping TransportReply) {
        let route: TransportRoute
        do {
            route = try provider.route(instanceId: params.instanceId)
        } catch let error as TrustPinErrors {
            reply(.failure(TransportError(code: mapTrustPinError(error), message: "TrustPin instance unavailable")))
            return
        } catch {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "TrustPin instance unavailable")))
            return
        }
        guard params.headers.count % 2 == 0 else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "headers must be name/value pairs")))
            return
        }
        guard let scheme = params.url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              params.url.host != nil else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "url must be http or https")))
            return
        }

        let key = TransportKey(token: params.sessionToken, id: params.requestId)
        let request = TransportRequest(params: params,
                                       instanceId: route.verdictInstanceId, verdicts: verdicts)
        request.onTerminal = { [weak self, weak request] in
            guard let self, let request else { return }
            self.remove(request)
        }
        guard let made = route.taskDelegate(TransportTaskDelegate(request)) else {
            reply(.failure(TransportError(code: ErrorCode.connectionFailed, message: "TrustPin delegate unavailable")))
            return
        }
        let taskDelegate = TransportTaskDelegateBox(made)
        lock.lock()
        if let refusal = admissionLocked(key) {
            lock.unlock()
            reply(.failure(refusal))
            return
        }
        requests[key] = request
        lock.unlock()

        var urlRequest = URLRequest(url: params.url)
        urlRequest.httpMethod = params.method
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.httpShouldHandleCookies = false
        for index in stride(from: 0, to: params.headers.count, by: 2) {
            urlRequest.addValue(params.headers[index + 1], forHTTPHeaderField: params.headers[index])
        }
        if params.streamedBody {
            // Handed out once, with the request: a second body is never
            // available (see `TransportTaskDelegate`).
            urlRequest.httpBodyStream = request.bodyStream()
        } else if let body = params.body, !body.isEmpty {
            urlRequest.httpBody = body
        }
        let prepared = urlRequest
        let session = route.session
        Task {
            // Attestation (plan 1.2): the provider's headers for this URL, only
            // those the request lacks; the forwarding delegate redoes this per
            // redirect hop.
            var outgoing = prepared
            let attestation = await route.attestation(prepared)
            for (name, value) in attestation where outgoing.value(forHTTPHeaderField: name) == nil {
                outgoing.setValue(value, forHTTPHeaderField: name)
            }
            guard request.run(session: session, request: outgoing, delegate: taskDelegate) else {
                reply(.failure(.cancelled))
                return
            }
            reply(.null)
        }
    }

    private func withRequest(_ token: String, _ id: Int, _ reply: @escaping TransportReply,
                             _ body: (TransportRequest) -> Void) {
        guard let request = request(token: token, id) else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments,
                                          message: "No such request in this session")))
            return
        }
        body(request)
    }

    func write(token: String, requestId: Int, chunk: Data, reply: @escaping TransportReply) {
        guard chunk.count <= TransportLimits.chunkMax else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "chunk too large")))
            return
        }
        withRequest(token, requestId, reply) { $0.write(chunk, reply) }
    }

    func finish(token: String, requestId: Int, reply: @escaping TransportReply) {
        withRequest(token, requestId, reply) { $0.finishBody(reply) }
    }

    func head(token: String, requestId: Int, reply: @escaping TransportReply) {
        withRequest(token, requestId, reply) { $0.requestHead(reply) }
    }

    func read(token: String, requestId: Int, max: Int, reply: @escaping TransportReply) {
        withRequest(token, requestId, reply) { $0.read(max: max, reply) }
    }

    func cancel(token: String, requestId: Int, reply: @escaping TransportReply) {
        lock.lock()
        let request = requests.removeValue(forKey: TransportKey(token: token, id: requestId))
        lock.unlock()
        request?.cancel()
        reply(.null)
    }
}

/// The `cloud.trustpin.sdk.flutter/transport` method channel (plan 1.2):
/// decodes the calls, runs them on the engine, encodes the replies.
final class TransportPlugin: NSObject, @unchecked Sendable {

    static let channelName = "cloud.trustpin.sdk.flutter/transport"

    let engine: TransportEngine

    init(engine: TransportEngine) {
        self.engine = engine
    }

    /// Registers the channel: a background task queue on iOS; macOS has
    /// none, and `ResultBox` replies through the main thread.
    static func register(with registrar: FlutterPluginRegistrar) -> TransportPlugin {
        let plugin = TransportPlugin(engine: TransportEngine(provider: PinnedSessions.shared))
        #if os(iOS)
        let messenger = registrar.messenger()
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: messenger,
            codec: FlutterStandardMethodCodec.sharedInstance(),
            taskQueue: messenger.makeBackgroundTaskQueue?()
        )
        #else
        let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger)
        #endif
        channel.setMethodCallHandler { [plugin] call, result in
            plugin.handle(call, result: result)
        }
        return plugin
    }

    func detach() {
        engine.detach()
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let box = ResultBox(result)
        let reply: TransportReply = { outcome in
            switch outcome {
            case .success(let value):
                if let data = value.value as? Data {
                    box.deliver(FlutterStandardTypedData(bytes: data))
                } else {
                    box.deliver(value.value)
                }
            case .failure(let error):
                box.deliver(FlutterError(code: error.code, message: error.message, details: nil))
            }
        }
        guard let args = call.arguments as? [String: Any] else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Arguments must be a map")))
            return
        }
        guard let token = args[TransportArg.sessionToken] as? String else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Missing sessionToken")))
            return
        }
        if call.method == TransportMethod.attach {
            guard let root = args[TransportArg.root] as? Bool else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Missing root")))
                return
            }
            reply(engine.attach(sessionToken: token, root: root,
                                run: (args[TransportArg.run] as? NSNumber)?.intValue))
            return
        }
        if call.method == TransportMethod.detach {
            engine.detachSession(token: token)
            reply(.null)
            return
        }
        guard let requestId = (args[TransportArg.requestId] as? NSNumber)?.intValue else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Missing requestId")))
            return
        }
        switch call.method {
        case TransportMethod.start:
            guard let params = Self.startParams(sessionToken: token, requestId: requestId, args) else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Invalid start arguments")))
                return
            }
            engine.start(params, reply: reply)
        case TransportMethod.write:
            guard let chunk = (args[TransportArg.chunk] as? FlutterStandardTypedData)?.data else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Missing chunk")))
                return
            }
            engine.write(token: token, requestId: requestId, chunk: chunk, reply: reply)
        case TransportMethod.finish:
            engine.finish(token: token, requestId: requestId, reply: reply)
        case TransportMethod.head:
            engine.head(token: token, requestId: requestId, reply: reply)
        case TransportMethod.read:
            let max = (args[TransportArg.max] as? NSNumber)?.intValue ?? TransportLimits.readMax
            engine.read(token: token, requestId: requestId, max: max, reply: reply)
        case TransportMethod.cancel:
            engine.cancel(token: token, requestId: requestId, reply: reply)
        default:
            box.deliver(FlutterMethodNotImplemented)
        }
    }

    private static func startParams(sessionToken: String, requestId: Int,
                                    _ args: [String: Any]) -> TransportStartParams? {
        guard let method = args[TransportArg.method] as? String, !method.isEmpty,
              let rawURL = args[TransportArg.url] as? String,
              let url = URL(string: rawURL) else { return nil }
        let rawHeaders = (args[TransportArg.headers] as? [Any]) ?? []
        var headers: [String] = []
        for item in rawHeaders {
            guard let text = item as? String else { return nil }
            headers.append(text)
        }
        let body = (args[TransportArg.body] as? FlutterStandardTypedData)?.data
        if let body, body.count > TransportLimits.inlineBodyMax { return nil }
        let instanceId = args[TransportArg.instanceId] as? String
        return TransportStartParams(
            sessionToken: sessionToken,
            requestId: requestId,
            instanceId: (instanceId?.isEmpty ?? true) ? nil : instanceId,
            method: method,
            url: url,
            headers: headers,
            body: body,
            streamedBody: (args[TransportArg.streamedBody] as? Bool) ?? false,
            followRedirects: (args[TransportArg.followRedirects] as? Bool) ?? true,
            maxRedirects: (args[TransportArg.maxRedirects] as? NSNumber)?.intValue ?? 5
        )
    }
}
