import Foundation
import TrustPinKit

/// Where a transport request goes: the session, the task delegate of a
/// request (the transport's own, behind the instance's pinning), the instance
/// id the SDK reports in validation events, and the instance's attestation
/// headers.
struct TransportRoute: Sendable {
    let session: URLSession
    /// Nil only when the pinning delegate could not be made: the request
    /// fails, it never runs without it.
    let taskDelegate: @Sendable (TransportTaskDelegate) -> (any URLSessionTaskDelegate)?
    let verdictInstanceId: String
    let attestation: @Sendable (URLRequest) async -> [String: String]
}

/// Gives the session of a TrustPin instance. Production uses
/// `PinnedSessions.shared`; tests inject a plain session.
protocol TransportSessionProvider: Sendable {
    func route(instanceId: String?) throws -> TransportRoute
}

/// One pinned `URLSession` per TrustPin instance, for the life of the
/// process (plan 1.3). The session's delegate is the SDK's forwarding
/// delegate, `makeURLSessionDelegate(forwardingTo:)`, around the transport's
/// delegate: every server-trust challenge, at session and task level, is
/// answered by the instance's pinning, and the SDK registers the session for
/// its flush on configuration change. Instances never share a session or a
/// connection pool. A session is created on the first request of its
/// instance; creation failures are not remembered, so the next request tries
/// again.
///
/// `@unchecked Sendable`: the registry is guarded by `lock`.
final class PinnedSessions: TransportSessionProvider, @unchecked Sendable {

    static let shared = PinnedSessions()

    /// The id the SDK reports the default instance under, in validation
    /// events (the verdict table's key).
    static let defaultInstanceId = "default"

    /// The registry key of the default instance: not a valid instance id, so
    /// no named instance can share its session.
    private static let defaultKey = "\u{0}default"

    private let lock = NSLock()
    private var routes: [String: TransportRoute] = [:]

    /// Cookies and cache are left to Dart; native timeouts are unbounded in
    /// practice (Dart enforces its own).
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = TransportLimits.nativeTimeout
        configuration.timeoutIntervalForResource = TransportLimits.nativeTimeout
        return configuration
    }

    /// The route of an instance: no id (or an empty one) is `TrustPin.default`;
    /// any other id is exactly `TrustPin.instance(id:)`, which refuses
    /// `"default"` and invalid ids with `invalidProjectConfig`. The same
    /// rule as Android, where `TrustPin.instance("default")` is refused too:
    /// an explicit `"default"` never reaches the default instance.
    func route(instanceId: String?) throws -> TransportRoute {
        let named = instanceId.flatMap { $0.isEmpty ? nil : $0 }
        let key = named ?? Self.defaultKey
        lock.lock()
        defer { lock.unlock() }
        if let route = routes[key] { return route }

        let trustPin = try named.map { try TrustPin.instance(id: $0) } ?? TrustPin.default
        let verdictInstanceId = named ?? Self.defaultInstanceId
        let delegate = TransportSessionDelegate()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "cloud.trustpin.flutter.transport.\(verdictInstanceId)"
        let session = URLSession(
            configuration: Self.configuration(),
            delegate: trustPin.makeURLSessionDelegate(forwardingTo: delegate),
            delegateQueue: queue
        )
        HandshakeVerdicts.shared.watchConfigurationChanges(of: trustPin, instanceId: verdictInstanceId)
        let route = TransportRoute(
            session: session,
            // Every task has its own delegate, wrapped like the session's:
            // URLSession asks a task's delegate first, so its server-trust
            // challenges and redirects go through the instance's pinning
            // and attestation as the session's would.
            taskDelegate: { trustPin.makeURLSessionDelegate(forwardingTo: $0) as? URLSessionTaskDelegate },
            verdictInstanceId: verdictInstanceId,
            attestation: { request in await trustPin.attestationHeaders(for: request) }
        )
        routes[key] = route
        return route
    }
}
