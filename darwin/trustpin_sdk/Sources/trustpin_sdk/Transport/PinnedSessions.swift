import Foundation
import TrustPinKit

/// Where a transport request goes: the session, its transport delegate, the
/// instance id the SDK reports in validation events, and the instance's
/// attestation headers.
struct TransportRoute: Sendable {
    let session: URLSession
    let delegate: TransportSessionDelegate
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

    /// The SDK reports the default instance as `"default"`, a name
    /// `TrustPin.instance(id:)` refuses, so it cannot clash with a named one.
    static let defaultInstanceId = "default"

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

    func route(instanceId: String?) throws -> TransportRoute {
        let key = instanceId.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultInstanceId
        lock.lock()
        defer { lock.unlock() }
        if let route = routes[key] { return route }

        let trustPin = try TrustPinSDKPlugin.instance(id: key == Self.defaultInstanceId ? nil : key)
        let delegate = TransportSessionDelegate()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "cloud.trustpin.flutter.transport.\(key)"
        let session = URLSession(
            configuration: Self.configuration(),
            delegate: trustPin.makeURLSessionDelegate(forwardingTo: delegate),
            delegateQueue: queue
        )
        HandshakeVerdicts.shared.watchConfigurationChanges(of: trustPin, instanceId: key)
        let route = TransportRoute(
            session: session,
            delegate: delegate,
            verdictInstanceId: key,
            attestation: { request in await trustPin.attestationHeaders(for: request) }
        )
        routes[key] = route
        return route
    }
}
