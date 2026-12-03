import Foundation
import TrustPinKit
import XCTest
@testable import trustpin_sdk

/// The Apple transport's reason correlation (plan 1.2, AM-235): a refused
/// handshake arrives as a URL error without its reason, so the code comes
/// from the SDK's validation events.
final class HandshakeVerdictsTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_000)
        var now: Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
    }

    private func failure(_ code: String, instance: String = "default", domain: String = "api.example.com")
        -> ValidationHubEvent {
        .failure(instanceId: instance, domain: domain, code: code, message: "m", certificatePem: "")
    }

    func testRecordDuringTask() {
        let clock = Clock()
        let verdicts = HandshakeVerdicts(now: { clock.now })
        let taskStart = clock.now
        clock.advance(1)
        verdicts.receive(failure("PINS_MISMATCH"))
        XCTAssertEqual(verdicts.code(instanceId: "default", host: "api.example.com", taskStart: taskStart),
                       "PINS_MISMATCH")
        XCTAssertEqual(verdicts.code(instanceId: "default", host: "API.Example.com", taskStart: taskStart),
                       "PINS_MISMATCH", "hosts compare case-insensitively")
        XCTAssertEqual(verdicts.code(instanceId: "payments", host: "api.example.com", taskStart: taskStart),
                       "HANDSHAKE_REJECTED", "records are per instance")
    }

    func testCachedRejectionUsesHeldRecord() {
        let clock = Clock()
        let verdicts = HandshakeVerdicts(now: { clock.now })
        verdicts.receive(failure("PLATFORM_TRUST_FAILED"))
        clock.advance(30)
        // A later task is refused from the SDK's cache: no new event.
        XCTAssertEqual(verdicts.code(instanceId: "default", host: "api.example.com", taskStart: clock.now),
                       "PLATFORM_TRUST_FAILED")
        // A success for the host clears it.
        verdicts.receive(.success(instanceId: "default", domain: "api.example.com"))
        XCTAssertEqual(verdicts.code(instanceId: "default", host: "api.example.com", taskStart: clock.now),
                       "HANDSHAKE_REJECTED")
    }

    func testClearedOnConfigurationChange() {
        let verdicts = HandshakeVerdicts()
        verdicts.receive(failure("ALL_PINS_EXPIRED"))
        verdicts.receive(failure("DOMAIN_NOT_REGISTERED", instance: "payments"))
        let listener = verdicts.makeConfigurationChangeListener(instanceId: "default")
        listener.onConfigurationChange(TrustPinConfigurationChange(
            project: "p", previousVersion: 1, currentVersion: 2, affectedDomains: [],
            reason: .newConfiguration
        ))
        XCTAssertEqual(verdicts.code(instanceId: "default", host: "api.example.com", taskStart: Date()),
                       "HANDSHAKE_REJECTED")
        XCTAssertEqual(verdicts.code(instanceId: "payments", host: "api.example.com", taskStart: Date()),
                       "DOMAIN_NOT_REGISTERED", "another instance keeps its records")
    }

    func testFallbackHandshakeRejected() {
        let verdicts = HandshakeVerdicts()
        // Codes that are not refusals are never recorded.
        verdicts.receive(failure("FETCH_CERTIFICATE_TIMEOUT"))
        XCTAssertEqual(verdicts.code(instanceId: "default", host: "api.example.com", taskStart: Date()),
                       "HANDSHAKE_REJECTED")

        // A trust-shaped URL error is a refusal, correlated or not; anything else is a
        // connection failure.
        let refusals = [NSURLErrorCancelled, NSURLErrorSecureConnectionFailed,
                        NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                        NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid,
                        NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired]
        for code in refusals {
            let error = NSError(domain: NSURLErrorDomain, code: code)
            XCTAssertEqual(TransportErrors.classify(error, verdicts: verdicts, instanceId: "default",
                                                    host: "api.example.com", taskStart: Date()).code,
                           "HANDSHAKE_REJECTED", "URL error \(code)")
        }
        verdicts.receive(failure("PINS_MISMATCH"))
        XCTAssertEqual(TransportErrors.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled),
                                                verdicts: verdicts, instanceId: "default",
                                                host: "api.example.com", taskStart: Date()).code,
                       "PINS_MISMATCH")
        XCTAssertEqual(TransportErrors.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost),
                                                verdicts: verdicts, instanceId: "default",
                                                host: "api.example.com", taskStart: Date()).code,
                       "CONNECTION_FAILED")
    }
}
