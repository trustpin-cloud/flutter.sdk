import Foundation

/// Names of the Flutter method-channel calls handled by this plugin.
enum Method {
    static let setup = "setup"
    static let setupWithNativeBundle = "setupWithNativeBundle"
    static let setLogLevel = "setLogLevel"
    static let validateConnection = "validateConnection"
    static let awaitConfiguration = "awaitConfiguration"
    static let isConfigurationLoaded = "isConfigurationLoaded"
    static let attestationHeaders = "attestationHeaders"
    static let redirectedRequestHeaders = "redirectedRequestHeaders"
}

/// Keys used in the method-call argument map. Keep in sync with the Dart side.
///
/// Both `iosFileName` and `macosFileName` are declared here because the Dart
/// side sends every per-platform key in one call; the native handler reads the
/// one matching the platform it was compiled for (see `handleSetupWithNativeBundle`).
enum Arg {
    static let organizationId = "organizationId"
    static let projectId = "projectId"
    static let publicKey = "publicKey"
    static let instanceId = "instanceId"
    static let configurationURL = "configurationURL"
    static let mode = "mode"
    static let logLevel = "logLevel"
    static let host = "host"
    static let port = "port"
    static let timeoutMs = "timeoutMs"
    static let iosFileName = "iosFileName"
    static let macosFileName = "macosFileName"
    static let embeddedConfigurationFile = "embeddedConfigurationFile"
    static let url = "url"
    static let method = "method"
    static let headers = "headers"
}

/// Keys of the validation- and log-event maps sent to Dart. Keep in sync
/// with the Dart side.
enum EventKey {
    static let kind = "kind"
    static let outcome = "outcome"
    static let instanceId = "instanceId"
    static let domain = "domain"
    static let code = "code"
    static let message = "message"
    static let certificatePem = "certificatePem"
    static let level = "level"
}

/// Values of `EventKey.kind` on the validation event channel. Keep in sync
/// with the Dart side.
enum EventKind {
    static let success = "success"
    static let failure = "failure"
    static let outcome = "outcome"
}

/// Keys of the verification-outcome map sent to Dart. Keep in sync with the
/// Dart side.
enum OutcomeKey {
    static let isAccepted = "isAccepted"
    static let matchedPin = "matchedPin"
    static let caCoverage = "caCoverage"
}

/// Error codes returned to Dart. Keep in sync with the Dart side.
enum ErrorCode {
    // Plugin-level codes: argument parsing, cancellation, and the per-method
    // fallbacks for unclassified errors.
    static let invalidArguments = "INVALID_ARGUMENTS"
    static let cancelled = "CANCELLED"
    static let setup = "SETUP_ERROR"
    static let setLogLevel = "SET_LOG_LEVEL_ERROR"
    static let validateConnection = "VALIDATE_CONNECTION_ERROR"
    static let awaitConfiguration = "AWAIT_CONFIGURATION_ERROR"
    static let attestationHeaders = "ATTESTATION_HEADERS_ERROR"
    // A native error case this plugin does not know (see mapTrustPinError).
    // The same code Dart uses for an error it cannot classify.
    static let unknown = "UNKNOWN_ERROR"

    // Stable codes for native SDK error cases (see mapTrustPinError).
    static let invalidProjectConfig = "INVALID_PROJECT_CONFIG"
    static let alreadyInitialized = "ALREADY_INITIALIZED"
    static let errorFetchingPinningInfo = "ERROR_FETCHING_PINNING_INFO"
    static let invalidServerCert = "INVALID_SERVER_CERT"
    static let pinsMismatch = "PINS_MISMATCH"
    static let allPinsExpired = "ALL_PINS_EXPIRED"
    static let configurationValidationFailed = "CONFIGURATION_VALIDATION_FAILED"
    static let domainNotRegistered = "DOMAIN_NOT_REGISTERED"
    static let fetchCertificateTimeout = "FETCH_CERTIFICATE_TIMEOUT"
    static let configIntegrityFailed = "CONFIG_INTEGRITY_FAILED"
    // The system does not trust the server's chain, or the certificate is not
    // valid for the host. Refused in every mode; not a setup problem.
    static let platformTrustFailed = "PLATFORM_TRUST_FAILED"

    // Codes of the native HTTP transport (plan 1.2), produced only by
    // requests sent through it.
    static let handshakeRejected = "HANDSHAKE_REJECTED"
    static let insecureRedirect = "INSECURE_REDIRECT"
    static let redirectLimit = "REDIRECT_LIMIT"
    static let bodyNotReplayable = "BODY_NOT_REPLAYABLE"
    static let connectionFailed = "CONNECTION_FAILED"
}

/// Default TCP port used when callers omit `port`.
let defaultTLSPort: Int = 443
