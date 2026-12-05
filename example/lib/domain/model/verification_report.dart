import 'package:trustpin_sdk/trustpin_sdk.dart';

/// Where a [VerificationReport] came from.
enum VerificationSource {
  /// Returned by `TrustPin.validateConnection`.
  validateConnection,

  /// Delivered by `TrustPin.verificationOutcomes` for a connection the SDK
  /// verified, such as the handshake of a pinned request.
  outcomeStream,
}

/// How the native SDK decided one verification of [domain]: whether the
/// server was accepted, which kind of pin matched and whether the domain's
/// certificate authority policy matched.
class VerificationReport {
  final String domain;
  final TrustPinVerificationOutcome outcome;
  final VerificationSource source;

  const VerificationReport({
    required this.domain,
    required this.outcome,
    required this.source,
  });

  /// One log line: `api.example.com: accepted, matched pin leafKey, CA
  /// coverage notConfigured`.
  String get summary =>
      '$domain: ${outcome.isAccepted ? 'accepted' : 'refused'}, '
      'matched pin ${outcome.matchedPin.name}, '
      'CA coverage ${outcome.caCoverage.name}';
}
