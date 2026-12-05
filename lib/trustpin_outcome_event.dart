import 'trustpin_verification_outcome.dart';

/// How the native TrustPin SDK decided one verification.
///
/// Delivered through `TrustPin.verificationOutcomes`, once per verification,
/// accepted or rejected, for every TrustPin instance. Like validation events,
/// outcomes are observational: the connection has already been allowed or
/// rejected when one arrives, and nothing done with it changes that.
class TrustPinOutcomeEvent {
  /// Identifier of the TrustPin instance that ran the verification.
  /// `'default'` for `TrustPin.shared`.
  final String instanceId;

  /// The domain the server was verified for.
  final String domain;

  /// How the verification was decided.
  final TrustPinVerificationOutcome outcome;

  /// Creates an outcome event. Exposed for testing; production events are
  /// decoded from the platform stream.
  const TrustPinOutcomeEvent({
    required this.instanceId,
    required this.domain,
    required this.outcome,
  });

  /// Decodes an `outcome` event map received from the platform event
  /// channel: `{kind: 'outcome', instanceId, domain, outcome: {isAccepted,
  /// matchedPin, caCoverage}}`.
  ///
  /// Throws a [FormatException] when the outcome cannot be read; an unknown
  /// value is never mapped to a guess.
  factory TrustPinOutcomeEvent.fromMap(Map<Object?, Object?> map) {
    final outcome = map['outcome'];
    if (outcome is! Map) {
      throw FormatException('outcome is not a map', outcome);
    }
    return TrustPinOutcomeEvent(
      instanceId: map['instanceId'] as String? ?? 'default',
      domain: map['domain'] as String? ?? '',
      outcome:
          TrustPinVerificationOutcome.fromMap(outcome.cast<Object?, Object?>()),
    );
  }

  @override
  String toString() =>
      'TrustPinOutcomeEvent(instance: $instanceId, domain: $domain, $outcome)';
}
