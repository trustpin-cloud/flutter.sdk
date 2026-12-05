#if canImport(Flutter)
@preconcurrency import Flutter
#elseif canImport(FlutterMacOS)
@preconcurrency import FlutterMacOS
#endif
import Foundation
import TrustPinKit

/// One event of the `PluginValidationHub`. `Sendable`, so it can cross from
/// the SDK's calling thread to the main queue; `wire` is the map Dart reads.
enum ValidationHubEvent: Sendable {
    case success(instanceId: String, domain: String)
    case failure(instanceId: String, domain: String, code: String, message: String, certificatePem: String)
    case outcome(instanceId: String, domain: String, outcome: TrustPinVerificationOutcome)

    /// - `kind: "success"`: `instanceId`, `domain`, `code` = null.
    /// - `kind: "failure"`: `instanceId`, `domain`, `code`, `message`, `certificatePem`.
    /// - `kind: "outcome"`: `instanceId`, `domain`, `outcome` =
    ///   `{isAccepted, matchedPin, caCoverage}`.
    var wire: [String: Any] {
        switch self {
        case let .success(instanceId, domain):
            return [
                EventKey.kind: EventKind.success,
                EventKey.instanceId: instanceId,
                EventKey.domain: domain,
                // A null code marks a success event on the Dart side.
                EventKey.code: NSNull(),
            ]
        case let .failure(instanceId, domain, code, message, certificatePem):
            return [
                EventKey.kind: EventKind.failure,
                EventKey.instanceId: instanceId,
                EventKey.domain: domain,
                EventKey.code: code,
                EventKey.message: message,
                EventKey.certificatePem: certificatePem,
            ]
        case let .outcome(instanceId, domain, outcome):
            return [
                EventKey.kind: EventKind.outcome,
                EventKey.instanceId: instanceId,
                EventKey.domain: domain,
                EventKey.outcome: outcome.wire,
            ]
        }
    }
}

/// Receives every event of the `PluginValidationHub`, on the SDK's calling
/// thread (which may be a TLS handshake thread): it must not block.
protocol ValidationEventConsumer: AnyObject, Sendable {
    func receive(_ event: ValidationHubEvent)
}

/// The plugin's one listener on the native SDK's global validation listener.
///
/// Installed when the plugin registers with its first engine and removed
/// when it detaches from its last one (several engines share it: add-to-app,
/// `FlutterEngineGroup`). iOS reports engine detach to published plugins;
/// macOS has no detach callback, so there the listener stays installed for
/// the life of the process.
///
/// Every verdict and every outcome becomes one `ValidationHubEvent`, handed
/// to each consumer: each engine's Dart event sink while Dart listens, and
/// any correlator the plugin registers for itself, always.
///
/// `@unchecked Sendable`: mutable state is guarded by `lock`.
final class PluginValidationHub: TrustPinValidationListener, @unchecked Sendable {

    /// The process-wide hub over `TrustPin.setValidationListener`.
    static let shared = PluginValidationHub { TrustPin.setValidationListener($0) }

    private let install: @Sendable ((any TrustPinValidationListener)?) -> Void
    private let lock = NSLock()
    private var engines = 0
    private var consumers: [ObjectIdentifier: any ValidationEventConsumer] = [:]

    /// `install` sets the SDK listener; tests pass a recorder.
    init(install: @escaping @Sendable ((any TrustPinValidationListener)?) -> Void) {
        self.install = install
    }

    func attach() {
        lock.lock(); defer { lock.unlock() }
        engines += 1
        if engines == 1 { install(self) }
    }

    func detach() {
        lock.lock(); defer { lock.unlock() }
        guard engines > 0 else { return }
        engines -= 1
        if engines == 0 { install(nil) }
    }

    func add(_ consumer: any ValidationEventConsumer) {
        lock.lock(); defer { lock.unlock() }
        consumers[ObjectIdentifier(consumer)] = consumer
    }

    func remove(_ consumer: any ValidationEventConsumer) {
        lock.lock(); defer { lock.unlock() }
        consumers[ObjectIdentifier(consumer)] = nil
    }

    func makeStreamHandler() -> StreamHandler {
        StreamHandler(hub: self)
    }

    // MARK: TrustPinValidationListener

    func onValidationFailure(
        instanceId: String,
        domain: String,
        error: TrustPinErrors,
        presentedCertificate: Data
    ) {
        deliver(.failure(
            instanceId: instanceId,
            domain: domain,
            code: mapTrustPinError(error),
            message: error.localizedDescription,
            certificatePem: pemEncodedCertificate(presentedCertificate)
        ))
    }

    func onValidationSuccess(instanceId: String, domain: String) {
        deliver(.success(instanceId: instanceId, domain: domain))
    }

    func onValidationOutcome(
        instanceId: String,
        domain: String,
        outcome: TrustPinVerificationOutcome
    ) {
        deliver(.outcome(instanceId: instanceId, domain: domain, outcome: outcome))
    }

    private func deliver(_ event: ValidationHubEvent) {
        lock.lock()
        let snapshot = Array(consumers.values)
        lock.unlock()
        for consumer in snapshot {
            consumer.receive(event)
        }
    }

    /// One engine's validation event channel: its Dart sink becomes a
    /// consumer while Dart listens. `close()` removes it when the engine goes
    /// away without a Dart-side cancel.
    final class StreamHandler: NSObject, FlutterStreamHandler {

        private let hub: PluginValidationHub
        private var consumer: SinkConsumer?

        init(hub: PluginValidationHub) {
            self.hub = hub
        }

        func onListen(
            withArguments arguments: Any?,
            eventSink events: @escaping FlutterEventSink
        ) -> FlutterError? {
            close()
            let consumer = SinkConsumer(sink: events)
            self.consumer = consumer
            hub.add(consumer)
            return nil
        }

        func onCancel(withArguments arguments: Any?) -> FlutterError? {
            close()
            return nil
        }

        func close() {
            if let consumer {
                hub.remove(consumer)
            }
            consumer = nil
        }
    }
}

/// Forwards hub events to one engine's Dart event sink. The sink must be
/// invoked on the platform main thread, so every event hops through the main
/// queue; an async dispatch keeps the SDK's calling thread unblocked.
///
/// `@unchecked Sendable`: the captured `FlutterEventSink` is not `Sendable`,
/// but it is only ever invoked from the main queue.
private final class SinkConsumer: ValidationEventConsumer, @unchecked Sendable {

    private let sink: FlutterEventSink

    init(sink: @escaping FlutterEventSink) {
        self.sink = sink
    }

    func receive(_ event: ValidationHubEvent) {
        DispatchQueue.main.async { [sink] in
            sink(event.wire)
        }
    }
}

/// Encodes DER certificate bytes as a PEM string (64-character Base64 lines
/// between BEGIN/END markers).
private func pemEncodedCertificate(_ der: Data) -> String {
    let base64 = der.base64EncodedString(
        options: [.lineLength64Characters, .endLineWithLineFeed]
    )
    return "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----"
}
