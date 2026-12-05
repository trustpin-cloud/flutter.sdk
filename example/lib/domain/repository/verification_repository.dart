import '../model/verification_report.dart';

/// Boundary for `TrustPin.validateConnection`: connect to a host and report
/// how the native SDK accepted it. Implementations translate SDK exceptions
/// into `DomainError`.
abstract interface class VerificationRepository {
  Future<VerificationReport> validateConnection(String host, {int port = 443});
}
