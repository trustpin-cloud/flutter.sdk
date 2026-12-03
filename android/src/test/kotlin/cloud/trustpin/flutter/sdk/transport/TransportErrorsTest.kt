package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.kotlin.sdk.TrustPinError
import java.io.IOException
import java.net.ConnectException
import java.net.ProtocolException
import java.security.cert.CertificateException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException
import kotlin.test.Test
import kotlin.test.assertEquals

internal class TransportErrorsTest {

    /** The shape of a TrustPin refusal on OkHttp (ExtendedTrustPinManager). */
    private fun refusal(cause: Throwable?): IOException =
        SSLHandshakeException("handshake failed").apply {
            initCause(CertificateException("TrustPin validation failed for hostname: example.com", cause))
        }

    @Test
    fun walksCauseChainToTrustPinError() {
        assertEquals("PINS_MISMATCH", transportErrorCode(refusal(TrustPinError.PinsMismatch)))
        assertEquals("PLATFORM_TRUST_FAILED", transportErrorCode(refusal(TrustPinError.PlatformTrustFailed)))
        assertEquals("DOMAIN_NOT_REGISTERED", transportErrorCode(refusal(TrustPinError.DomainNotRegistered)))
        assertEquals("FETCH_CERTIFICATE_TIMEOUT", transportErrorCode(refusal(TrustPinError.Timeout)))
        // OkHttp may wrap the failure once more (a retried route, an async call).
        val wrapped = IOException("canceled due to failure").apply { initCause(refusal(TrustPinError.AllPinsExpired)) }
        assertEquals("ALL_PINS_EXPIRED", transportErrorCode(wrapped))
        // An earlier attempt kept as suppressed counts too.
        val retried = ConnectException("retry failed").apply { addSuppressed(refusal(TrustPinError.PinsMismatch)) }
        assertEquals("PINS_MISMATCH", transportErrorCode(retried))
        // Client creation failures surface as the bare error.
        assertEquals("UNSUPPORTED_DEVICE", transportErrorCode(TrustPinError.UnsupportedDevice))
    }

    @Test
    fun certificateExceptionWithoutCauseIsHandshakeRejected() {
        assertEquals("HANDSHAKE_REJECTED", transportErrorCode(refusal(null)))
        assertEquals("HANDSHAKE_REJECTED", transportErrorCode(SSLPeerUnverifiedException("Hostname example.com not verified")))
        // TrustPinConnectionGuard's refusal of another host's connection.
        assertEquals(
            "HANDSHAKE_REJECTED",
            transportErrorCode(IOException("a connection opened for another host cannot carry this request")),
        )
    }

    @Test
    fun guardCodesAndOtherFailures() {
        assertEquals("INSECURE_REDIRECT", transportErrorCode(TransportException("INSECURE_REDIRECT", "x")))
        assertEquals("REDIRECT_LIMIT", transportErrorCode(ProtocolException("Too many follow-up requests: 21")))
        assertEquals("CONNECTION_FAILED", transportErrorCode(ConnectException("Connection refused")))
        assertEquals("CONNECTION_FAILED", transportErrorCode(SSLHandshakeException("protocol_version")))
        assertEquals("CONNECTION_FAILED", transportErrorCode(IllegalStateException("anything else")))
    }
}
