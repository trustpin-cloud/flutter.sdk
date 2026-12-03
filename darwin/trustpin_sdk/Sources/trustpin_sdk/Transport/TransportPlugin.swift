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
    static let start = "start"
    static let write = "write"
    static let finish = "finish"
    static let head = "head"
    static let read = "read"
    static let cancel = "cancel"
}

enum TransportArg {
    static let sessionToken = "sessionToken"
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

/// One engine's request table (plan 1.2, "Protocol"). Requests are keyed by
/// the `requestId` Dart allocates. A request leaves the table when it
/// delivered its end of body or an error through `head` or `read`, or was
/// cancelled. A call for a request that is not in the table fails with
/// `CANCELLED` (`cancel` succeeds: it is idempotent).
///
/// `@unchecked Sendable`: the table is guarded by `lock`.
final class TransportEngine: @unchecked Sendable {

    private let provider: any TransportSessionProvider
    private let verdicts: HandshakeVerdicts
    private let lock = NSLock()
    private var sessionToken: String?
    private var requests: [Int: TransportRequest] = [:]

    init(provider: any TransportSessionProvider, verdicts: HandshakeVerdicts = .shared) {
        self.provider = provider
        self.verdicts = verdicts
    }

    /// A Dart isolate (re)attached: requests of any other session, left by a
    /// hot restart, are cancelled.
    func attach(sessionToken token: String) {
        lock.lock()
        sessionToken = token
        let stale = requests.values.filter { $0.sessionToken != token }
        for request in stale { requests[request.requestId] = nil }
        lock.unlock()
        for request in stale { request.cancel() }
    }

    /// The engine went away: every request is cancelled.
    func detach() {
        lock.lock()
        let all = Array(requests.values)
        requests = [:]
        lock.unlock()
        for request in all { request.cancel() }
    }

    func request(_ id: Int) -> TransportRequest? {
        lock.lock()
        defer { lock.unlock() }
        return requests[id]
    }

    private func remove(_ request: TransportRequest) {
        lock.lock()
        if requests[request.requestId] === request { requests[request.requestId] = nil }
        lock.unlock()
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

        lock.lock()
        guard requests[params.requestId] == nil else {
            lock.unlock()
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "requestId in use")))
            return
        }
        let request = TransportRequest(params: params, sessionToken: sessionToken,
                                       instanceId: route.verdictInstanceId, verdicts: verdicts)
        request.onTerminal = { [weak self, weak request] in
            guard let self, let request else { return }
            self.remove(request)
        }
        requests[params.requestId] = request
        lock.unlock()

        var urlRequest = URLRequest(url: params.url)
        urlRequest.httpMethod = params.method
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.httpShouldHandleCookies = false
        for index in stride(from: 0, to: params.headers.count, by: 2) {
            urlRequest.addValue(params.headers[index + 1], forHTTPHeaderField: params.headers[index])
        }
        if !params.streamedBody, let body = params.body, !body.isEmpty {
            urlRequest.httpBody = body
        }
        let prepared = urlRequest
        Task {
            // Attestation (plan 1.2): the provider's headers for this URL, only
            // those the request lacks; the forwarding delegate redoes this per
            // redirect hop.
            var outgoing = prepared
            let attestation = await route.attestation(prepared)
            for (name, value) in attestation where outgoing.value(forHTTPHeaderField: name) == nil {
                outgoing.setValue(value, forHTTPHeaderField: name)
            }
            let task: URLSessionTask = params.streamedBody
                ? route.session.uploadTask(withStreamedRequest: outgoing)
                : route.session.dataTask(with: outgoing)
            route.delegate.register(request, for: task)
            guard request.bind(task) else {
                route.delegate.unregister(task)
                reply(.failure(.cancelled))
                return
            }
            task.resume()
            reply(.null)
        }
    }

    private func withRequest(_ id: Int, _ reply: @escaping TransportReply,
                             _ body: (TransportRequest) -> Void) {
        guard let request = request(id) else {
            reply(.failure(.cancelled))
            return
        }
        body(request)
    }

    func write(requestId: Int, chunk: Data, reply: @escaping TransportReply) {
        guard chunk.count <= TransportLimits.chunkMax else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "chunk too large")))
            return
        }
        withRequest(requestId, reply) { $0.write(chunk, reply) }
    }

    func finish(requestId: Int, reply: @escaping TransportReply) {
        withRequest(requestId, reply) { $0.finishBody(reply) }
    }

    func head(requestId: Int, reply: @escaping TransportReply) {
        withRequest(requestId, reply) { $0.requestHead(reply) }
    }

    func read(requestId: Int, max: Int, reply: @escaping TransportReply) {
        withRequest(requestId, reply) { $0.read(max: max, reply) }
    }

    func cancel(requestId: Int, reply: @escaping TransportReply) {
        lock.lock()
        let request = requests.removeValue(forKey: requestId)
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
        if call.method == TransportMethod.attach {
            guard let token = args[TransportArg.sessionToken] as? String else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Missing sessionToken")))
                return
            }
            engine.attach(sessionToken: token)
            reply(.null)
            return
        }
        guard let requestId = (args[TransportArg.requestId] as? NSNumber)?.intValue else {
            reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Missing requestId")))
            return
        }
        switch call.method {
        case TransportMethod.start:
            guard let params = Self.startParams(requestId: requestId, args) else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Invalid start arguments")))
                return
            }
            engine.start(params, reply: reply)
        case TransportMethod.write:
            guard let chunk = (args[TransportArg.chunk] as? FlutterStandardTypedData)?.data else {
                reply(.failure(TransportError(code: ErrorCode.invalidArguments, message: "Missing chunk")))
                return
            }
            engine.write(requestId: requestId, chunk: chunk, reply: reply)
        case TransportMethod.finish:
            engine.finish(requestId: requestId, reply: reply)
        case TransportMethod.head:
            engine.head(requestId: requestId, reply: reply)
        case TransportMethod.read:
            let max = (args[TransportArg.max] as? NSNumber)?.intValue ?? TransportLimits.readMax
            engine.read(requestId: requestId, max: max, reply: reply)
        case TransportMethod.cancel:
            engine.cancel(requestId: requestId, reply: reply)
        default:
            box.deliver(FlutterMethodNotImplemented)
        }
    }

    private static func startParams(requestId: Int, _ args: [String: Any]) -> TransportStartParams? {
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
