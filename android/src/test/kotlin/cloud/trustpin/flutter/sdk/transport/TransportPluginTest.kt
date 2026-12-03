package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.kotlin.sdk.TrustPinError
import io.flutter.plugin.common.MethodCall
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer

/** The channel side of the transport: argument decoding, the request table, `attach`. */
internal class TransportPluginTest {

    private val server: MockWebServer = TestTls.httpsServer()

    @AfterTest
    fun tearDown() = server.shutdown()

    private fun TransportPlugin.call(method: String, args: Map<String, Any?>): RecordingReply =
        RecordingReply().also { handle(MethodCall(method, args), it) }

    private fun startArgs(id: Int, path: String = "/") = mapOf(
        "requestId" to id,
        "instanceId" to null,
        "method" to "GET",
        "url" to server.url(path).toString(),
        "headers" to listOf("Accept", "text/plain"),
        "body" to null,
        "streamedBody" to false,
        "followRedirects" to true,
        "maxRedirects" to 5,
    )

    @Test
    fun startHeadReadRoundTrip() {
        server.enqueue(MockResponse().setBody("hi"))
        val plugin = TransportPlugin(TestTls.clients())
        plugin.call("attach", mapOf("sessionToken" to "a")).value()
        assertNull(plugin.call("start", startArgs(1)).value())

        @Suppress("UNCHECKED_CAST")
        val head = plugin.call("head", mapOf("requestId" to 1)).value() as Map<String, Any?>
        assertEquals(200, head["status"])
        assertEquals("hi", String(plugin.call("read", mapOf("requestId" to 1, "max" to 1024)).value() as ByteArray))
        assertNull(plugin.call("read", mapOf("requestId" to 1, "max" to 1024)).value())
        assertEquals(0, plugin.activeRequests)
        assertEquals("text/plain", server.takeRequest().getHeader("Accept"))
    }

    @Test
    fun attachCancelsOtherSessions() {
        server.enqueue(MockResponse().setBody("slow").setHeadersDelay(2, java.util.concurrent.TimeUnit.SECONDS))
        val plugin = TransportPlugin(TestTls.clients())
        plugin.call("attach", mapOf("sessionToken" to "before-restart")).value()
        plugin.call("start", startArgs(1)).value()
        val head = plugin.call("head", mapOf("requestId" to 1))

        // Hot restart: the new isolate attaches with another token.
        plugin.call("attach", mapOf("sessionToken" to "after-restart")).value()

        assertEquals("CANCELLED", head.code())
        assertEquals(0, plugin.activeRequests)
    }

    @Test
    fun detachCancelsEverything() {
        server.enqueue(MockResponse().setBody("slow").setHeadersDelay(2, java.util.concurrent.TimeUnit.SECONDS))
        val plugin = TransportPlugin(TestTls.clients())
        plugin.call("attach", mapOf("sessionToken" to "a")).value()
        plugin.call("start", startArgs(1)).value()
        val head = plugin.call("head", mapOf("requestId" to 1))

        plugin.cancelAll()

        assertEquals("CANCELLED", head.code())
        assertEquals(0, plugin.activeRequests)
    }

    @Test
    fun unknownRequestIsCancelledAndCancelIsIdempotent() {
        val plugin = TransportPlugin(TestTls.clients())
        assertEquals("CANCELLED", plugin.call("head", mapOf("requestId" to 9)).code())
        assertEquals("CANCELLED", plugin.call("read", mapOf("requestId" to 9, "max" to 1)).code())
        assertEquals("CANCELLED", plugin.call("write", mapOf("requestId" to 9, "chunk" to ByteArray(1))).code())
        assertNull(plugin.call("cancel", mapOf("requestId" to 9)).value())
        assertNull(plugin.call("cancel", mapOf("requestId" to 9)).value())
    }

    @Test
    fun clientCreationFailureIsMappedAndRetried() {
        var attempts = 0
        val plugin = TransportPlugin(
            PinnedClients {
                attempts += 1
                if (attempts == 1) throw TrustPinError.UnsupportedDevice
                TestTls.transportClient()
            },
        )
        server.enqueue(MockResponse().setBody("second time"))
        assertEquals("UNSUPPORTED_DEVICE", plugin.call("start", startArgs(1)).code())
        assertEquals(0, plugin.activeRequests)
        assertNull(plugin.call("start", startArgs(2)).value())
        assertEquals(200, (plugin.call("head", mapOf("requestId" to 2)).value() as Map<*, *>)["status"])
    }

    @Test
    fun badArgumentsAreRefused() {
        val plugin = TransportPlugin(TestTls.clients())
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs(1) + ("url" to "not a url")).code())
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs(2) + ("headers" to listOf("odd"))).code())
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", mapOf("requestId" to 3)).code())
        assertEquals(0, plugin.activeRequests)
    }
}
