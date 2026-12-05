package cloud.trustpin.flutter.sdk.transport

import java.util.concurrent.TimeUnit
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer

/**
 * Redirects are followed by OkHttp; [TransportRedirectGuard] polices every hop
 * (plan 1.2, AM-242). Each test runs a whole transport call, so the codes are
 * the ones Dart receives.
 */
internal class TransportRedirectGuardTest {

    private val servers = mutableListOf<MockWebServer>()
    private val clients = TestTls.clients()

    private fun https() = TestTls.httpsServer().also { servers += it }
    private fun http() = TestTls.httpServer().also { servers += it }

    @AfterTest
    fun tearDown() {
        servers.forEach { it.shutdown() }
    }

    private fun redirectTo(location: String, code: Int = 302) =
        MockResponse().setResponseCode(code).setHeader("Location", location)

    @Test
    fun refusesHttpAfterHttps() {
        val secure = https()
        val plain = http()
        plain.enqueue(MockResponse().setBody("must not be reached"))
        secure.enqueue(redirectTo(plain.url("/plain").toString()))

        val call = startCall(clients, request(secure.url("/start").toString()))

        assertEquals("INSECURE_REDIRECT", headCode(call))
        assertEquals(1, secure.requestCount)
        // Nothing was written to the http server: not even a request line.
        assertEquals(0, plain.requestCount)
        assertNull(plain.takeRequest(200, TimeUnit.MILLISECONDS))
    }

    @Test
    fun refusesHttpAfterHttpsAnywhereInTheChain() {
        // http -> https -> http: the second hop is http after https.
        val secure = https()
        val plain = http()
        plain.enqueue(redirectTo(secure.url("/up").toString()))
        secure.enqueue(redirectTo(plain.url("/down").toString()))
        plain.enqueue(MockResponse().setBody("must not be reached"))

        val call = startCall(clients, request(plain.url("/start").toString()))

        assertEquals("INSECURE_REDIRECT", headCode(call))
        assertEquals(1, plain.requestCount)
    }

    @Test
    fun allowsHttpToHttps() {
        val secure = https()
        val plain = http()
        plain.enqueue(redirectTo(secure.url("/secure").toString(), 301))
        secure.enqueue(MockResponse().setBody("ok"))

        val call = startCall(clients, request(plain.url("/start").toString()))
        val head = headOf(call)

        assertEquals(200, head["status"])
        assertEquals(secure.url("/secure").toString(), head["url"])
        assertEquals(
            listOf(mapOf("status" to 301, "method" to "GET", "url" to secure.url("/secure").toString())),
            head["redirects"],
        )
        assertEquals("ok", String(readAll(call)))
    }

    @Test
    fun stripsCredentialsCrossOrigin() {
        val origin = https()
        val other = https()
        // Same origin first: credentials stay.
        origin.enqueue(redirectTo(origin.url("/same").toString()))
        // Then another origin (another port): credentials go, and stay gone.
        origin.enqueue(redirectTo(other.url("/other").toString()))
        other.enqueue(redirectTo(origin.url("/back").toString()))
        origin.enqueue(MockResponse().setBody("done"))

        val call = startCall(
            clients,
            request(
                origin.url("/start").toString(),
                headers = listOf(
                    "Authorization", "Bearer secret",
                    "Cookie", "a=1",
                    "Cookie2", "b=2",
                    "X-Kept", "yes",
                ),
            ),
        )
        assertEquals(200, headOf(call)["status"])

        val start = origin.takeRequest()
        val same = origin.takeRequest()
        val crossed = other.takeRequest()
        val back = origin.takeRequest()
        for (kept in listOf(start, same)) {
            assertEquals("Bearer secret", kept.getHeader("Authorization"))
            assertEquals("a=1", kept.getHeader("Cookie"))
            assertEquals("b=2", kept.getHeader("Cookie2"))
        }
        for (dropped in listOf(crossed, back)) {
            assertNull(dropped.getHeader("Authorization"))
            assertNull(dropped.getHeader("Cookie"))
            assertNull(dropped.getHeader("Cookie2"))
            assertEquals("yes", dropped.getHeader("X-Kept"))
        }
    }

    @Test
    fun limitCounts() {
        val server = https()
        repeat(10) { server.enqueue(redirectTo(server.url("/hop$it").toString())) }

        // Two redirects are followed; the third is refused before its hop.
        val call = startCall(clients, request(server.url("/start").toString(), maxRedirects = 2))

        assertEquals("REDIRECT_LIMIT", headCode(call))
        assertEquals(3, server.requestCount)
    }

    @Test
    fun zeroLimitRefusesTheFirstRedirect() {
        val server = https()
        server.enqueue(redirectTo(server.url("/next").toString()))

        val call = startCall(clients, request(server.url("/start").toString(), maxRedirects = 0))

        assertEquals("REDIRECT_LIMIT", headCode(call))
        assertEquals(1, server.requestCount)
    }

    @Test
    fun notFollowingReturnsTheRedirect() {
        val server = https()
        server.enqueue(redirectTo(server.url("/next").toString()))

        val call = startCall(clients, request(server.url("/start").toString(), followRedirects = false))
        val head = headOf(call)

        assertEquals(302, head["status"])
        assertEquals(emptyList<Any>(), head["redirects"])
        assertEquals(1, server.requestCount)
    }

    @Test
    fun streamedBodyOn307IsNotReplayable() {
        val server = https()
        server.enqueue(redirectTo(server.url("/again").toString(), 307))

        val call = startCall(
            clients,
            request(server.url("/upload").toString(), method = "POST", streamedBody = true),
        )
        val finish = RecordingReply()
        call.finish(finish)

        assertEquals("BODY_NOT_REPLAYABLE", headCode(call))
        assertEquals(1, server.requestCount)
    }
}
