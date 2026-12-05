package cloud.trustpin.flutter.sdk

import cloud.trustpin.kotlin.sdk.TrustPinError
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * Error codes are a contract with Dart (`TrustPinException` getters), so the
 * expected values are written out here rather than read from [ErrorCode].
 */
internal class ErrorMappingTest {

    private val expected: Map<TrustPinError, String> = mapOf(
        TrustPinError.InvalidProjectConfig to "INVALID_PROJECT_CONFIG",
        TrustPinError.SetupInProgress to "SETUP_IN_PROGRESS",
        TrustPinError.AlreadyInitialized to "ALREADY_INITIALIZED",
        TrustPinError.LockTimeout to "LOCK_TIMEOUT",
        TrustPinError.NotInitialized to "INVALID_PROJECT_CONFIG",
        TrustPinError.ErrorFetchingPinningInfo to "ERROR_FETCHING_PINNING_INFO",
        TrustPinError.InvalidServerCert to "INVALID_SERVER_CERT",
        TrustPinError.PlatformTrustFailed to "PLATFORM_TRUST_FAILED",
        TrustPinError.PinsMismatch to "PINS_MISMATCH",
        TrustPinError.AllPinsExpired to "ALL_PINS_EXPIRED",
        TrustPinError.ConfigurationValidationFailed to "CONFIGURATION_VALIDATION_FAILED",
        TrustPinError.DomainNotRegistered to "DOMAIN_NOT_REGISTERED",
        TrustPinError.Timeout to "FETCH_CERTIFICATE_TIMEOUT",
        TrustPinError.SSLContextSetupFailed to "SSL_CONTEXT_SETUP_FAILED",
        TrustPinError.UnsupportedDevice to "UNSUPPORTED_DEVICE",
        TrustPinError.ConfigIntegrityError to "CONFIG_INTEGRITY_FAILED",
    )

    @Test
    fun platformTrustFailedMapsToOwnCode() {
        assertEquals("PLATFORM_TRUST_FAILED", mapTrustPinError(TrustPinError.PlatformTrustFailed))
    }

    @Test
    fun everyCaseMapped() {
        for ((error, code) in expected) {
            assertEquals(code, mapTrustPinError(error), error.toString())
        }
        // The sealed class's cases, as the compiled SDK declares them: a case
        // added in a later SDK must be added to the table above (and to the
        // `when`, which has no `else` and stops compiling first).
        val declared = TrustPinError::class.java.declaredClasses
            .filter { TrustPinError::class.java.isAssignableFrom(it) }
            .map { it.getField("INSTANCE").get(null) }
            .toSet()
        assertEquals(declared, expected.keys)
    }

    @Test
    fun transportCodesHaveTheirWireNames() {
        assertEquals("HANDSHAKE_REJECTED", ErrorCode.HANDSHAKE_REJECTED)
        assertEquals("INSECURE_REDIRECT", ErrorCode.INSECURE_REDIRECT)
        assertEquals("REDIRECT_LIMIT", ErrorCode.REDIRECT_LIMIT)
        assertEquals("BODY_NOT_REPLAYABLE", ErrorCode.BODY_NOT_REPLAYABLE)
        assertEquals("CONNECTION_FAILED", ErrorCode.CONNECTION_FAILED)
        assertEquals("PLATFORM_TRUST_FAILED", ErrorCode.PLATFORM_TRUST_FAILED)
    }
}
