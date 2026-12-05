package cloud.trustpin.flutter.sdk

import cloud.trustpin.kotlin.sdk.TrustPinCACoverage
import cloud.trustpin.kotlin.sdk.TrustPinMatchedPin
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * The outcome wire form is `{isAccepted, matchedPin, caCoverage}` with the
 * Swift case names as strings, on both platforms (plan 2.1, AM-231). Dart
 * refuses any other string, so every native value must map to one of these.
 */
internal class OutcomeWireTest {

    private val matchedPinWire = mapOf(
        TrustPinMatchedPin.LEAF_CERTIFICATE to "leafCertificate",
        TrustPinMatchedPin.LEAF_KEY to "leafKey",
        TrustPinMatchedPin.ISSUER_KEY to "issuerKey",
        TrustPinMatchedPin.ROOT_KEY to "rootKey",
        TrustPinMatchedPin.NO_PIN to "noPin",
    )

    private val coverageWire = mapOf(
        TrustPinCACoverage.MATCHED to "matched",
        TrustPinCACoverage.NOT_MATCHED to "notMatched",
        TrustPinCACoverage.NOT_CONFIGURED to "notConfigured",
        TrustPinCACoverage.UNSUPPORTED to "unsupported",
        TrustPinCACoverage.EXPIRED to "expired",
        TrustPinCACoverage.INELIGIBLE_ORIGIN to "ineligibleOrigin",
        TrustPinCACoverage.INVALID_POLICY to "invalidPolicy",
        TrustPinCACoverage.UNAVAILABLE to "unavailable",
    )

    @Test
    fun everyMatchedPinMapped() {
        assertEquals(TrustPinMatchedPin.entries.toSet(), matchedPinWire.keys)
        for (value in TrustPinMatchedPin.entries) {
            assertEquals(matchedPinWire.getValue(value), value.toWire(), "$value")
        }
    }

    @Test
    fun everyCoverageMapped() {
        assertEquals(TrustPinCACoverage.entries.toSet(), coverageWire.keys)
        for (value in TrustPinCACoverage.entries) {
            assertEquals(coverageWire.getValue(value), value.toWire(), "$value")
        }
    }

    @Test
    fun outcomeMapCarriesTheThreeKeys() {
        assertEquals(
            mapOf("isAccepted" to true, "matchedPin" to "rootKey", "caCoverage" to "matched"),
            outcomeWire(true, TrustPinMatchedPin.ROOT_KEY, TrustPinCACoverage.MATCHED),
        )
    }
}
