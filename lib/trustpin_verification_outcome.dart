/// The kind of pin that accepted a server.
enum TrustPinMatchedPin {
  /// A pin of the hash of the server's certificate.
  leafCertificate,

  /// A pin of the hash of the server certificate's public key.
  leafKey,

  /// A certificate authority authorization for the key of the certificate
  /// that issued the server's certificate.
  issuerKey,

  /// A certificate authority authorization for the key of the root
  /// certificate the system's evaluation ended at.
  rootKey,

  /// No pin matched. A server accepted in permissive mode for a domain
  /// without pins also reports this.
  noPin,
}

/// Whether a domain's certificate authority policy matched a verification.
///
/// Reported for every verification, also when a leaf pin decided it, so that
/// an app can see whether its certificate authority policy would have
/// accepted the server.
enum TrustPinCACoverage {
  /// An authorization of the domain matched.
  matched,

  /// The policy applied and no authorization matched.
  notMatched,

  /// The domain has no certificate authority policy, or the verification
  /// ended before a domain's policy was looked at.
  notConfigured,

  /// The certificate authority policy cannot be identified reliably on this
  /// platform; the leaf pins of the domain apply.
  unsupported,

  /// Every authorization of the domain has expired.
  expired,

  /// The configuration in use is not one from which certificate authority
  /// policies apply; the leaf pins of the domain apply.
  ineligibleOrigin,

  /// The domain's certificate authority policy is not valid; the leaf pins of
  /// the domain apply.
  invalidPolicy,

  /// The certificate the policy needs was not available for this connection.
  unavailable,
}

/// How a verification was decided: whether the server was accepted, which
/// kind of pin matched, and whether the domain's certificate authority policy
/// would have matched.
///
/// Returned by `TrustPin.validateConnection` and delivered by
/// `TrustPin.verificationOutcomes`. It describes a decision already taken:
/// reading it never changes whether a connection is accepted.
class TrustPinVerificationOutcome {
  /// Whether the verification accepted the server.
  final bool isAccepted;

  /// The kind of pin that accepted the server, or [TrustPinMatchedPin.noPin].
  final TrustPinMatchedPin matchedPin;

  /// Whether the domain's certificate authority policy matched, and if not,
  /// why it could not.
  final TrustPinCACoverage caCoverage;

  /// Creates an outcome. Exposed for testing; production outcomes are
  /// decoded from the platform with [TrustPinVerificationOutcome.fromMap].
  const TrustPinVerificationOutcome({
    required this.isAccepted,
    required this.matchedPin,
    required this.caCoverage,
  });

  /// Decodes the platform form
  /// `{isAccepted: bool, matchedPin: String, caCoverage: String}`, where the
  /// strings are the enum value names.
  ///
  /// Throws a [FormatException] for a missing key, a value of the wrong type
  /// or an unknown name: an outcome that cannot be read is never guessed.
  factory TrustPinVerificationOutcome.fromMap(Map<Object?, Object?> map) {
    final isAccepted = map['isAccepted'];
    if (isAccepted is! bool) {
      throw FormatException('isAccepted is not a bool', isAccepted);
    }
    return TrustPinVerificationOutcome(
      isAccepted: isAccepted,
      matchedPin: _decode(TrustPinMatchedPin.values, 'matchedPin', map),
      caCoverage: _decode(TrustPinCACoverage.values, 'caCoverage', map),
    );
  }

  static T _decode<T extends Enum>(
      List<T> values, String key, Map<Object?, Object?> map) {
    final wire = map[key];
    for (final value in values) {
      if (value.name == wire) return value;
    }
    throw FormatException('Unknown $key', wire);
  }

  @override
  bool operator ==(Object other) =>
      other is TrustPinVerificationOutcome &&
      other.isAccepted == isAccepted &&
      other.matchedPin == matchedPin &&
      other.caCoverage == caCoverage;

  @override
  int get hashCode => Object.hash(isAccepted, matchedPin, caCoverage);

  @override
  String toString() => 'TrustPinVerificationOutcome(isAccepted: $isAccepted, '
      'matchedPin: ${matchedPin.name}, caCoverage: ${caCoverage.name})';
}
