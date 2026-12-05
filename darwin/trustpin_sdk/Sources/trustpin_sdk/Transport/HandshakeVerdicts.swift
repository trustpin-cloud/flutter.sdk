import Foundation
import TrustPinKit

/// The reason behind a refused handshake of a transport request (plan 1.2,
/// AM-235).
///
/// The SDK's forwarding delegate refuses a server with
/// `.cancelAuthenticationChallenge`, which reaches the task as a URL error
/// without the reason. The SDK reports definitive refusals to the validation
/// listener synchronously, before the challenge completes, so this table,
/// fed by the plugin's `PluginValidationHub`, holds the latest refusal per
/// `(instanceId, host)`:
///
/// - a failure event with a refusal code records it;
/// - a success event for the host clears it;
/// - the instance's configuration-change notification clears the instance.
///
/// On a refusal the transport uses a record made during the task's lifetime,
/// else a record still held (a cached rejection: the SDK does not re-notify
/// verdicts served from its cache), else `HANDSHAKE_REJECTED`. This is best
/// effort; the request is refused whatever code is reported. Nothing here
/// accepts or caches an acceptance.
///
/// `@unchecked Sendable`: mutable state is guarded by `lock`.
final class HandshakeVerdicts: ValidationEventConsumer, @unchecked Sendable {

    /// The process-wide table, registered on `PluginValidationHub.shared`.
    static let shared = HandshakeVerdicts()

    /// The failure codes that are refusals of the server.
    static let refusalCodes: Set<String> = [
        ErrorCode.pinsMismatch, ErrorCode.allPinsExpired,
        ErrorCode.domainNotRegistered, ErrorCode.platformTrustFailed,
    ]

    /// Most hosts a table keeps; the oldest record goes first.
    private static let capacity = 256

    private struct Key: Hashable {
        let instanceId: String
        let host: String
    }

    private struct Record {
        let code: String
        let at: Date
    }

    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var records: [Key: Record] = [:]
    private var watched: [String: TrustPinListenerRegistration] = [:]

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    // MARK: ValidationEventConsumer (called on SDK threads; must not block)

    func receive(_ event: ValidationHubEvent) {
        switch event {
        case let .failure(instanceId, domain, code, _, _):
            guard Self.refusalCodes.contains(code) else { return }
            let key = Key(instanceId: instanceId, host: domain.lowercased())
            let record = Record(code: code, at: now())
            lock.lock()
            records[key] = record
            if records.count > Self.capacity,
               let oldest = records.min(by: { $0.value.at < $1.value.at })?.key {
                records[oldest] = nil
            }
            lock.unlock()
        case let .success(instanceId, domain):
            let key = Key(instanceId: instanceId, host: domain.lowercased())
            lock.lock()
            records[key] = nil
            lock.unlock()
        case .outcome:
            return
        }
    }

    /// The code to report for a refused handshake of a task to `host` that
    /// started at `taskStart`.
    ///
    /// One record is kept per key, the latest, so the preference order of the
    /// plan (a record made during the task, else one still held) reduces to
    /// "the record, if any": a record newer than `taskStart` replaced any
    /// older one, and an older one is a verdict the SDK now serves from its
    /// cache without notifying again.
    func code(instanceId: String, host: String, taskStart: Date) -> String {
        let key = Key(instanceId: instanceId, host: host.lowercased())
        lock.lock()
        let record = records[key]
        lock.unlock()
        return record?.code ?? ErrorCode.handshakeRejected
    }

    func clear(instanceId: String) {
        lock.lock()
        records = records.filter { $0.key.instanceId != instanceId }
        lock.unlock()
    }

    /// A listener that clears `instanceId`'s records on its configuration
    /// change notification.
    func makeConfigurationChangeListener(instanceId: String) -> any TrustPinConfigurationChangeListener {
        ChangeListener(verdicts: self, instanceId: instanceId)
    }

    /// Registers the clearing listener on `trustPin` once per instance id.
    func watchConfigurationChanges(of trustPin: TrustPin, instanceId: String) {
        lock.lock()
        let known = watched[instanceId] != nil
        lock.unlock()
        guard !known else { return }
        let registration = trustPin.addConfigurationChangeListener(
            makeConfigurationChangeListener(instanceId: instanceId)
        )
        lock.lock()
        if watched[instanceId] == nil {
            watched[instanceId] = registration
            lock.unlock()
        } else {
            lock.unlock()
            registration.cancel()
        }
    }

    private final class ChangeListener: TrustPinConfigurationChangeListener, @unchecked Sendable {
        private weak var verdicts: HandshakeVerdicts?
        private let instanceId: String

        init(verdicts: HandshakeVerdicts, instanceId: String) {
            self.verdicts = verdicts
            self.instanceId = instanceId
        }

        func onConfigurationChange(_ change: TrustPinConfigurationChange) {
            verdicts?.clear(instanceId: instanceId)
        }
    }
}
