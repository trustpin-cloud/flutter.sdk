package cloud.trustpin.flutter.sdk

import cloud.trustpin.kotlin.sdk.TrustPinCACoverage
import cloud.trustpin.kotlin.sdk.TrustPinError
import cloud.trustpin.kotlin.sdk.TrustPinMatchedPin
import cloud.trustpin.kotlin.sdk.TrustPinValidationListener
import cloud.trustpin.kotlin.sdk.TrustPinVerificationOutcome
import java.security.cert.X509Certificate
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertSame
import org.mockito.Mockito.doReturn
import org.mockito.Mockito.mock

internal class PluginValidationHubTest {

    /** Records what the hub installs as the SDK's global validation listener. */
    private class RecordingInstaller {
        val installs = mutableListOf<TrustPinValidationListener?>()
        val current: TrustPinValidationListener? get() = installs.lastOrNull()
        fun install(listener: TrustPinValidationListener?) {
            installs.add(listener)
        }
    }

    @Test
    fun installedOnAttachRemovedOnLastDetach() {
        val installer = RecordingInstaller()
        val hub = PluginValidationHub(installer::install)

        hub.attach()
        assertEquals(1, installer.installs.size)
        assertNotNull(installer.current, "the first engine installs the listener")

        hub.attach()
        assertEquals(1, installer.installs.size, "a second engine reuses it")

        hub.detach()
        assertEquals(1, installer.installs.size, "one engine is still attached")

        hub.detach()
        assertEquals(2, installer.installs.size)
        assertNull(installer.current, "the last detach removes the listener")

        hub.detach()
        assertEquals(2, installer.installs.size, "an extra detach changes nothing")

        hub.attach()
        assertNotNull(installer.current, "a later attach installs it again")
    }

    @Test
    fun fansOutToCorrelator() {
        val installer = RecordingInstaller()
        val hub = PluginValidationHub(installer::install)
        val correlator = mutableListOf<Map<String, Any?>>()
        val dart = mutableListOf<Map<String, Any?>>()
        hub.attach()
        hub.addConsumer { correlator.add(it) }
        val listener = installer.current!!

        // No Dart subscriber yet: the correlator still receives every event.
        listener.onValidationOutcome("default", "a.example", outcome(true, TrustPinMatchedPin.LEAF_KEY, TrustPinCACoverage.NOT_CONFIGURED))

        val dartConsumer = ValidationEventConsumer { dart.add(it) }
        hub.addConsumer(dartConsumer)
        listener.onValidationSuccess("payments", "b.example")
        listener.onValidationFailure("default", "c.example", TrustPinError.PlatformTrustFailed, certificate())
        hub.removeConsumer(dartConsumer)
        listener.onValidationOutcome("default", "d.example", outcome(false, TrustPinMatchedPin.NO_PIN, TrustPinCACoverage.NOT_MATCHED))

        assertEquals(listOf("outcome", "success", "failure", "outcome"), correlator.map { it["kind"] })
        assertEquals(listOf("success", "failure"), dart.map { it["kind"] })

        assertEquals(
            mapOf(
                "kind" to "outcome",
                "instanceId" to "default",
                "domain" to "a.example",
                "outcome" to mapOf("isAccepted" to true, "matchedPin" to "leafKey", "caCoverage" to "notConfigured"),
            ),
            correlator[0],
        )
        assertEquals(
            mapOf("kind" to "success", "instanceId" to "payments", "domain" to "b.example", "code" to null),
            correlator[1],
        )
        val failure = correlator[2]
        assertEquals("PLATFORM_TRUST_FAILED", failure["code"])
        assertEquals("c.example", failure["domain"])
        assertEquals(
            "-----BEGIN CERTIFICATE-----\nAQID\n-----END CERTIFICATE-----",
            failure["certificatePem"],
        )
        assertSame(correlator[2], dart[1], "every consumer gets the same event")
    }

    @Test
    fun aThrowingConsumerDoesNotStopTheOthers() {
        val installer = RecordingInstaller()
        val hub = PluginValidationHub(installer::install)
        val received = mutableListOf<Any?>()
        hub.attach()
        hub.addConsumer { throw IllegalStateException("broken consumer") }
        hub.addConsumer { received.add(it["domain"]) }

        installer.current!!.onValidationSuccess("default", "a.example")

        assertEquals(listOf<Any?>("a.example"), received)
    }

    private fun certificate(): X509Certificate {
        val cert = mock(X509Certificate::class.java)
        doReturn(byteArrayOf(1, 2, 3)).`when`(cert).encoded
        return cert
    }

    /** The SDK's outcome has an internal constructor; tests build one reflectively. */
    private fun outcome(
        accepted: Boolean,
        pin: TrustPinMatchedPin,
        coverage: TrustPinCACoverage,
    ): TrustPinVerificationOutcome =
        TrustPinVerificationOutcome::class.java
            .getDeclaredConstructor(Boolean::class.javaPrimitiveType, TrustPinMatchedPin::class.java, TrustPinCACoverage::class.java)
            .apply { isAccessible = true }
            .newInstance(accepted, pin, coverage)
}
