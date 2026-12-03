import 'package:flutter/services.dart';

/// Exception thrown by TrustPin operations.
///
/// This exception provides detailed error information for certificate
/// validation failures and configuration issues. Use the convenience
/// getters to check for specific error types programmatically.
class TrustPinException implements Exception {
  /// The error code identifying the type of error.
  final String code;

  /// Human-readable error message.
  final String message;

  /// Additional error details (may be null).
  final dynamic details;

  /// Creates a new TrustPinException with the specified code and message.
  const TrustPinException(this.code, this.message, [this.details]);

  /// Creates a TrustPinException from a platform exception.
  ///
  /// This factory constructor is used internally to convert platform-specific
  /// exceptions into TrustPinException instances.
  factory TrustPinException.fromPlatformException(dynamic error) {
    if (error is PlatformException) {
      return TrustPinException(
        error.code,
        error.message ?? '',
        error.details,
      );
    }
    return TrustPinException('UNKNOWN_ERROR', error.toString());
  }

  @override
  String toString() => 'TrustPinException($code): $message';

  /// Returns true for an invalid project configuration error.
  bool get isInvalidProjectConfig => code == 'INVALID_PROJECT_CONFIG';

  /// Returns true if setup was called again on an already-initialized instance.
  ///
  /// Reconfiguration is not supported; use a separate named instance via
  /// `TrustPin.instance(id)` for a different pinning context.
  bool get isAlreadyInitialized => code == 'ALREADY_INITIALIZED';

  /// Returns true if pinning information could not be retrieved.
  bool get isErrorFetchingPinningInfo => code == 'ERROR_FETCHING_PINNING_INFO';

  /// Returns true if the host or port is not usable, or the connection failed
  /// before the server presented a certificate.
  bool get isInvalidServerCert => code == 'INVALID_SERVER_CERT';

  /// Returns true if the certificate was rejected for the given domain.
  bool get isPinsMismatch => code == 'PINS_MISMATCH';

  /// Returns true if the system does not trust the server's certificate
  /// chain, or the certificate is not valid for the host.
  ///
  /// The server is refused in every mode. This can mean the connection was
  /// intercepted: record it as a security event, and do not treat it as a
  /// setup problem (do not re-run setup or switch to another client).
  bool get isPlatformTrustFailed => code == 'PLATFORM_TRUST_FAILED';

  /// Returns true if TrustPin refused the server during the TLS handshake of
  /// a request sent through the plugin's native HTTP transport, and the
  /// platform did not report a more precise reason.
  bool get isHandshakeRejected => code == 'HANDSHAKE_REJECTED';

  /// Returns true if a request sent through the plugin's native HTTP
  /// transport was redirected from `https` to plain `http`. The redirect is
  /// refused before anything is sent to the `http` URL.
  bool get isInsecureRedirect => code == 'INSECURE_REDIRECT';

  /// Returns true if no usable pins remain for the given domain.
  bool get isAllPinsExpired => code == 'ALL_PINS_EXPIRED';

  /// Returns true if the domain is not configured (strict mode only).
  bool get isDomainNotRegistered => code == 'DOMAIN_NOT_REGISTERED';

  /// Returns true if the configuration was rejected.
  bool get isConfigurationValidationFailed =>
      code == 'CONFIGURATION_VALIDATION_FAILED';

  /// Returns true if the downloaded configuration failed the SDK's integrity
  /// check. Treat as a hard stop and do not retry blindly.
  bool get isConfigIntegrityFailed => code == 'CONFIG_INTEGRITY_FAILED';

  /// Returns true if `TrustPin.validateConnection`, `TrustPin.awaitConfiguration`
  /// or a configuration wait during a handshake exceeded its time limit. The
  /// name is kept from 7.x for compatibility.
  bool get isFetchCertificateTimeout => code == 'FETCH_CERTIFICATE_TIMEOUT';

  /// Returns true if another `setup` call was already in flight on the same
  /// instance. Distinct from an invalid configuration — the credentials may
  /// be correct; wait for the in-flight setup to finish or retry after a
  /// brief delay. Android only; iOS/macOS never produce this code.
  bool get isSetupInProgress => code == 'SETUP_IN_PROGRESS';

  /// Returns true if the SDK could not acquire an internal lock within its
  /// configured timeout. Treat as pathology: do not retry blindly.
  /// Android only; iOS/macOS never produce this code.
  bool get isLockTimeout => code == 'LOCK_TIMEOUT';

  /// Returns true if the platform's TLS stack failed to initialize while
  /// setting up the SDK's pinned socket factory or trust manager.
  /// Android only; iOS/macOS never produce this code.
  bool get isSslContextSetupFailed => code == 'SSL_CONTEXT_SETUP_FAILED';

  /// Returns true if the SDK refused to operate because the runtime
  /// environment is not a supported production Android device (for example
  /// an emulator or a non-OEM OS image running a release build). Treat as a
  /// hard stop; recovery is environmental, not code-side.
  /// Android only; iOS/macOS never produce this code.
  bool get isUnsupportedDevice => code == 'UNSUPPORTED_DEVICE';
}
