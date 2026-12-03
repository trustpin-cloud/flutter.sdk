package cloud.trustpin.flutter.sdk

import cloud.trustpin.kotlin.sdk.TrustPinCACoverage
import cloud.trustpin.kotlin.sdk.TrustPinMatchedPin
import cloud.trustpin.kotlin.sdk.TrustPinVerificationOutcome

/**
 * The outcome as sent to Dart: `{isAccepted, matchedPin, caCoverage}`, with
 * the Swift case names as strings, the same form on both platforms. Dart
 * refuses any other string.
 */
internal fun TrustPinVerificationOutcome.toWire(): Map<String, Any> =
    outcomeWire(isAccepted, matchedPin, caCoverage)

internal fun outcomeWire(
    isAccepted: Boolean,
    matchedPin: TrustPinMatchedPin,
    caCoverage: TrustPinCACoverage,
): Map<String, Any> = mapOf(
    OutcomeKey.IS_ACCEPTED to isAccepted,
    OutcomeKey.MATCHED_PIN to matchedPin.toWire(),
    OutcomeKey.CA_COVERAGE to caCoverage.toWire(),
)

// No `else`: a value added in a later SDK stops this file compiling instead
// of reaching Dart under another name.
internal fun TrustPinMatchedPin.toWire(): String = when (this) {
    TrustPinMatchedPin.LEAF_CERTIFICATE -> "leafCertificate"
    TrustPinMatchedPin.LEAF_KEY -> "leafKey"
    TrustPinMatchedPin.ISSUER_KEY -> "issuerKey"
    TrustPinMatchedPin.ROOT_KEY -> "rootKey"
    TrustPinMatchedPin.NO_PIN -> "noPin"
}

internal fun TrustPinCACoverage.toWire(): String = when (this) {
    TrustPinCACoverage.MATCHED -> "matched"
    TrustPinCACoverage.NOT_MATCHED -> "notMatched"
    TrustPinCACoverage.NOT_CONFIGURED -> "notConfigured"
    TrustPinCACoverage.UNSUPPORTED -> "unsupported"
    TrustPinCACoverage.EXPIRED -> "expired"
    TrustPinCACoverage.INELIGIBLE_ORIGIN -> "ineligibleOrigin"
    TrustPinCACoverage.INVALID_POLICY -> "invalidPolicy"
    TrustPinCACoverage.UNAVAILABLE -> "unavailable"
}
