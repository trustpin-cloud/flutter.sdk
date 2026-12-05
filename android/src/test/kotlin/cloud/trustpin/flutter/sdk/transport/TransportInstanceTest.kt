package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.kotlin.sdk.TrustPin
import cloud.trustpin.kotlin.sdk.TrustPinError
import kotlin.test.Test
import kotlin.test.assertFailsWith
import kotlin.test.assertSame

/**
 * The instance a transport request routes to is exactly the native one:
 * no id is `TrustPin.default`, a name is `TrustPin.instance(name)`, and a
 * name the SDK refuses ("default", blank, outside `[a-zA-Z0-9._-]`) fails
 * with `InvalidProjectConfig`, as the Swift SDK's `instance(id:)` does. It
 * never falls back to the default instance.
 */
internal class TransportInstanceTest {

    @Test
    fun noIdIsTheDefaultInstance() {
        assertSame(TrustPin.default, transportInstance(null))
        assertSame(TrustPin.default, transportInstance(""))
    }

    @Test
    fun aNameIsTheNativeNamedInstance() {
        assertSame(TrustPin.instance("payments"), transportInstance("payments"))
    }

    @Test
    fun namesTheSdkRefusesAreInvalidProjectConfig() {
        for (id in listOf("default", " ", "bad id", "a/b")) {
            assertFailsWith<TrustPinError.InvalidProjectConfig>(id) { transportInstance(id) }
        }
    }

    @Test
    fun theTransportMapsTheRefusalToInvalidProjectConfig() {
        val error = runCatching { transportInstance("default") }.exceptionOrNull()!!
        kotlin.test.assertEquals("INVALID_PROJECT_CONFIG", transportErrorCode(error))
    }
}
