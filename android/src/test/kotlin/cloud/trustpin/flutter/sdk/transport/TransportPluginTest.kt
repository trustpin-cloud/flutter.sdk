package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.kotlin.sdk.TrustPinError
import io.flutter.plugin.common.MethodCall
import java.net.ServerSocket
import java.util.concurrent.TimeUnit
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest

/**
 * The channel side of the transport: argument decoding, the request table
 * keyed by (session token, request id), `attach`, the in-flight cap, the
 * transport's own executor, and detach.
 */
internal class TransportPluginTest {

    private val server: MockWebServer = TestTls.httpsServer()
    private val plugins = mutableListOf<TransportPlugin>()

    @AfterTest
    fun tearDown() {
        plugins.forEach { it.unregister() }
        server.shutdown()
    }

    private fun plugin(clients: PinnedClients = TestTls.clients(), maxInFlight: Int = TransportPlugin.MAX_IN_FLIGHT) =
        TransportPlugin(clients, maxInFlight).also { plugins += it }

    private fun TransportPlugin.call(method: String, args: Map<String, Any?>): RecordingReply =
        RecordingReply().also { handle(MethodCall(method, args), it) }

    private fun TransportPlugin.attach(token: String, root: Boolean = true) =
        call("attach", mapOf("sessionToken" to token, "root" to root)).value()

    private fun TransportPlugin.on(token: String, method: String, id: Int, vararg extra: Pair<String, Any?>) =
        call(method, mapOf("sessionToken" to token, "requestId" to id) + extra)

    private fun startArgs(token: String, id: Int, path: String = "/", instanceId: String? = null) = mapOf(
        "sessionToken" to token,
        "requestId" to id,
        "instanceId" to instanceId,
        "method" to "GET",
        "url" to server.url(path).toString(),
        "headers" to listOf("Accept", "text/plain"),
        "body" to null,
        "streamedBody" to false,
        "followRedirects" to true,
        "maxRedirects" to 5,
    )

    private fun slowHead() = MockResponse().setBody("slow").setHeadersDelay(5, TimeUnit.SECONDS)

    @Test
    fun startHeadReadRoundTrip() {
        server.enqueue(MockResponse().setBody("hi"))
        val plugin = plugin()
        plugin.attach("a")
        assertNull(plugin.call("start", startArgs("a", 1)).value())

        @Suppress("UNCHECKED_CAST")
        val head = plugin.on("a", "head", 1).value() as Map<String, Any?>
        assertEquals(200, head["status"])
        assertEquals("hi", String(plugin.on("a", "read", 1, "max" to 1024).value() as ByteArray))
        assertNull(plugin.on("a", "read", 1, "max" to 1024).value())
        assertEquals(0, plugin.activeRequests)
        assertEquals("text/plain", server.takeRequest().getHeader("Accept"))
    }

    // --- Sessions: (token, id) keys, root and background attach ---

    @Test
    fun sameIdUnderTwoTokensStaysSeparate() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest) = MockResponse().setBody(request.path!!.removePrefix("/"))
        }
        val plugin = plugin()
        plugin.attach("root", root = true)
        plugin.attach("background", root = false)
        assertNull(plugin.call("start", startArgs("root", 1, "/for-root")).value())
        assertNull(plugin.call("start", startArgs("background", 1, "/for-background")).value())
        assertEquals(2, plugin.activeRequests)

        // Each session's request 1 is its own.
        plugin.on("background", "head", 1).value()
        assertEquals("for-background", String(plugin.on("background", "read", 1, "max" to 1024).value() as ByteArray))
        plugin.on("root", "head", 1).value()

        // Cancelling one leaves the other alone; the cancelled one is gone.
        assertNull(plugin.on("background", "cancel", 1).value())
        assertEquals("INVALID_ARGUMENTS", plugin.on("background", "read", 1, "max" to 1024).code())
        assertEquals("for-root", String(plugin.on("root", "read", 1, "max" to 1024).value() as ByteArray))
        assertNull(plugin.on("root", "read", 1, "max" to 1024).value())
        assertEquals(0, plugin.activeRequests)
    }

    @Test
    fun aCallForAnotherSessionsIdNeverTouchesIt() {
        server.enqueue(slowHead())
        val plugin = plugin()
        plugin.attach("root")
        plugin.attach("background", root = false)
        plugin.call("start", startArgs("root", 7)).value()
        val head = plugin.on("root", "head", 7)

        assertEquals("INVALID_ARGUMENTS", plugin.on("background", "head", 7).code())
        assertEquals("INVALID_ARGUMENTS", plugin.on("background", "read", 7, "max" to 1).code())
        assertEquals("INVALID_ARGUMENTS", plugin.on("background", "write", 7, "chunk" to ByteArray(1)).code())
        assertEquals("INVALID_ARGUMENTS", plugin.on("background", "finish", 7).code())
        assertNull(plugin.on("background", "cancel", 7).value(), "cancel stays idempotent")
        assertEquals("INVALID_ARGUMENTS", plugin.on("unknown", "head", 7).code())

        assertFalse(head.answersWithin(300), "the root request is untouched")
        assertEquals(1, plugin.activeRequests)
        assertEquals(200, (head.value() as Map<*, *>)["status"])
    }

    @Test
    fun nonRootAttachDoesNotCancel() {
        server.enqueue(slowHead())
        val plugin = plugin()
        plugin.attach("root")
        plugin.call("start", startArgs("root", 1)).value()
        val head = plugin.on("root", "head", 1)

        // A background isolate attaches while the root request is in flight.
        plugin.attach("background", root = false)

        assertFalse(head.answersWithin(300), "the root request is not cancelled")
        assertEquals(1, plugin.activeRequests)
        assertEquals(200, (head.value() as Map<*, *>)["status"])
    }

    @Test
    fun rootAttachCancelsStaleTokens() {
        server.enqueue(slowHead())
        server.enqueue(slowHead())
        val plugin = plugin()
        plugin.attach("before-restart")
        plugin.attach("background-before-restart", root = false)
        plugin.call("start", startArgs("before-restart", 1)).value()
        plugin.call("start", startArgs("background-before-restart", 1)).value()
        val rootHead = plugin.on("before-restart", "head", 1)
        val backgroundHead = plugin.on("background-before-restart", "head", 1)

        // Hot restart: the new root isolate attaches with another token.
        plugin.attach("after-restart")

        assertEquals("CANCELLED", rootHead.code())
        assertEquals("CANCELLED", backgroundHead.code())
        assertEquals(0, plugin.activeRequests)
        // A stale session cannot start again.
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs("before-restart", 2)).code())
        assertEquals(0, plugin.activeRequests)
    }

    @Test
    fun firstRootAttachKeepsBackgroundSessionsOfTheSameRun() {
        server.enqueue(slowHead())
        val plugin = plugin()
        // A background isolate makes the first request of the run.
        plugin.attach("background", root = false)
        plugin.call("start", startArgs("background", 1)).value()
        val head = plugin.on("background", "head", 1)

        plugin.attach("root")

        assertFalse(head.answersWithin(300), "the background request is not cancelled")
        assertEquals(200, (head.value() as Map<*, *>)["status"])
    }

    @Test
    fun startWithoutAttachIsRefused() {
        val plugin = plugin()
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs("never-attached", 1)).code())
        assertEquals(0, plugin.activeRequests)
    }

    // --- Detach ---

    @Test
    fun detachCancelsEverything() {
        server.enqueue(slowHead())
        val plugin = plugin()
        plugin.attach("a")
        plugin.call("start", startArgs("a", 1)).value()
        val head = plugin.on("a", "head", 1)

        plugin.unregister()

        assertEquals("CANCELLED", head.code())
        assertEquals(0, plugin.activeRequests)
    }

    @Test
    fun startAfterDetachAddsNoEntry() {
        val plugin = plugin()
        plugin.attach("a")
        // A start already on the task queue when the engine detaches.
        plugin.unregister()
        assertEquals("CANCELLED", plugin.call("start", startArgs("a", 1)).code())
        assertEquals(0, plugin.activeRequests)
        assertEquals(0, server.requestCount, "nothing was sent")
    }

    @Test
    fun startRacingDetachLeavesNoOrphan() {
        repeat(50) { round ->
            val plugin = plugin()
            plugin.attach("a")
            val starter = Thread { plugin.call("start", startArgs("a", round)) }
            starter.start()
            plugin.unregister()
            starter.join(10_000)
            assertEquals(0, plugin.activeRequests, "round $round left an orphan")
        }
    }

    // --- Session table: idle background sessions leave it ---

    private fun TransportPlugin.detachSession(token: String) =
        call("detach", mapOf("sessionToken" to token)).value()

    private fun TransportPlugin.reattach(token: String, run: Any?) =
        call("attach", mapOf("sessionToken" to token, "root" to false, "run" to run))

    /** Many background isolates, one request each: the table stays bounded. */
    @Test
    fun idleBackgroundSessionsLeaveTheTable() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest) = MockResponse().setBody("ok")
        }
        val plugin = plugin()
        plugin.attach("root")
        repeat(50) { n ->
            val token = "background-$n"
            plugin.attach(token, root = false)
            assertNull(plugin.call("start", startArgs(token, 1)).value())
            plugin.on(token, "head", 1).value()
            assertEquals("ok", String(plugin.on(token, "read", 1, "max" to 1024).value() as ByteArray))
            assertNull(plugin.on(token, "read", 1, "max" to 1024).value())
            assertNull(plugin.detachSession(token))
        }
        assertEquals(1, plugin.sessionCount, "only the root session stays")
        assertEquals(0, plugin.activeRequests)
    }

    @Test
    fun detachKeepsTheRootAndSessionsWithLiveRequests() {
        server.enqueue(slowHead())
        val plugin = plugin()
        plugin.attach("root")
        plugin.attach("background", root = false)
        plugin.call("start", startArgs("background", 1)).value()
        val head = plugin.on("background", "head", 1)

        assertNull(plugin.detachSession("background"))
        assertNull(plugin.detachSession("root"))

        assertFalse(head.answersWithin(300), "the live request is untouched")
        assertEquals(200, (head.value() as Map<*, *>)["status"])
        assertEquals(2, plugin.sessionCount)
    }

    @Test
    fun reattachAfterDetachKeepsTheRunRule() {
        val plugin = plugin()
        plugin.attach("root")
        val run = plugin.attach("background", root = false)
        assertTrue(run is Int, "attach answers the run")
        plugin.detachSession("background")
        assertEquals(0, plugin.sessionCount - 1)

        // Same run: the session comes back and can start.
        assertEquals(run, plugin.reattach("background", run).value())
        server.enqueue(slowHead())
        assertNull(plugin.call("start", startArgs("background", 1)).value())
        plugin.on("background", "cancel", 1).value()
        plugin.detachSession("background")

        // Hot restart: a session of the earlier run cannot come back.
        plugin.attach("after-restart")
        assertEquals("CANCELLED", plugin.reattach("background", run).code())
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs("background", 2)).code())
        assertEquals(1, plugin.sessionCount)
    }

    @Test
    fun aBackgroundSessionFromBeforeTheFirstRootRejoinsItsRun() {
        val plugin = plugin()
        val run = plugin.attach("background", root = false)
        plugin.detachSession("background")
        plugin.attach("root")
        assertEquals(run, plugin.reattach("background", run).value())
    }

    // --- Start racing a cancel ---

    @Test
    fun startCancelledBeforeEnqueueRepliesCancelled() {
        lateinit var plugin: TransportPlugin
        // The engine detaches between the table insert and the enqueue.
        plugin = TransportPlugin(TestTls.clients(), beforeEnqueue = { plugin.unregister() })
            .also { plugins += it }
        plugin.attach("a")
        assertEquals("CANCELLED", plugin.call("start", startArgs("a", 1)).code())
        assertEquals(0, plugin.activeRequests)
        assertEquals(0, server.requestCount, "nothing was sent")
    }

    // --- In-flight cap and the transport's own executor ---

    @Test
    fun startsAboveTheCapAreRefused() {
        repeat(3) { server.enqueue(slowHead()) }
        val plugin = plugin(maxInFlight = 2)
        plugin.attach("a")
        assertNull(plugin.call("start", startArgs("a", 1)).value())
        assertNull(plugin.call("start", startArgs("a", 2)).value())
        assertEquals("TOO_MANY_REQUESTS", plugin.call("start", startArgs("a", 3)).code())
        assertEquals(2, plugin.activeRequests)

        // A slot frees when a request ends.
        plugin.on("a", "cancel", 1).value()
        assertNull(plugin.call("start", startArgs("a", 3)).value())
        assertEquals(2, plugin.activeRequests)
    }

    @Test
    fun blockingWorkRunsOnTheTransportExecutor() {
        server.enqueue(MockResponse().setBody("x"))
        val plugin = plugin()
        plugin.attach("a")
        plugin.call("start", startArgs("a", 1)).value()
        plugin.on("a", "head", 1).value()
        val read = plugin.on("a", "read", 1, "max" to 1024)
        read.value()
        assertTrue(
            read.thread.startsWith(TransportPlugin.THREAD_PREFIX),
            "read answered on ${read.thread}, not on the transport's executor",
        )
    }

    /**
     * Uploads stalled in a pipe write (the peer never completes the
     * handshake) hold one transport thread each; a request of another
     * instance still gets its head and body. On the shared IO dispatcher
     * (64 threads) the stalled writes starved every other request.
     */
    @Test
    fun stalledUploadsDoNotStarveOtherRequests() {
        val stalledCount = 64
        server.enqueue(MockResponse().setBody("still served"))
        ServerSocket(0, stalledCount * 2).use { stalled ->
            val plugin = plugin()
            plugin.attach("a")
            // https: the handshake never completes, so nothing drains the pipe.
            val stalledUrl = "https://127.0.0.1:${stalled.localPort}/up"
            val blocked = (1..stalledCount).map { id ->
                plugin.call(
                    "start",
                    startArgs("a", id) + mapOf("method" to "POST", "url" to stalledUrl, "streamedBody" to true),
                ).value()
                // Four chunks fill the 256 KiB pipe; the fifth blocks.
                repeat(4) { plugin.on("a", "write", id, "chunk" to ByteArray(64 * 1024)).value() }
                plugin.on("a", "write", id, "chunk" to ByteArray(64 * 1024))
            }
            assertFalse(blocked.last().answersWithin(300), "the uploads are stalled")

            plugin.call("start", startArgs("a", 1000, instanceId = "other")).value()
            assertEquals(200, (plugin.on("a", "head", 1000).value() as Map<*, *>)["status"])
            assertEquals("still served", String(plugin.on("a", "read", 1000, "max" to 1024).value(10) as ByteArray))

            // Every blocked write is released by its cancel.
            (1..stalledCount).forEach { plugin.on("a", "cancel", it).value() }
            blocked.forEach { assertEquals("CANCELLED", it.code(seconds = 5)) }
        }
    }

    @Test
    fun cancelReleasesABlockedRead() {
        // A peer that sends the head and one byte of a 10-byte body, then holds.
        ServerSocket(0).use { peer ->
            val accepted = mutableListOf<java.net.Socket>()
            val server = kotlin.concurrent.thread {
                runCatching {
                    val socket = peer.accept().also { synchronized(accepted) { accepted += it } }
                    val input = socket.getInputStream().bufferedReader()
                    while (input.readLine()?.isNotEmpty() == true) Unit
                    socket.getOutputStream().apply {
                        write("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nx".toByteArray())
                        flush()
                    }
                }
            }
            val plugin = plugin()
            plugin.attach("a")
            plugin.call("start", startArgs("a", 1) + ("url" to "http://127.0.0.1:${peer.localPort}/")).value()
            plugin.on("a", "head", 1).value()
            assertEquals("x", String(plugin.on("a", "read", 1, "max" to 1024).value() as ByteArray))
            val read = plugin.on("a", "read", 1, "max" to 1024)
            assertFalse(read.answersWithin(300), "the read is blocked")

            plugin.on("a", "cancel", 1).value()

            assertEquals("CANCELLED", read.code(seconds = 5))
            assertEquals(0, plugin.activeRequests)
            server.join(2000)
            synchronized(accepted) { accepted.forEach { it.close() } }
        }
    }

    // --- Arguments and client creation ---

    @Test
    fun clientCreationFailureIsMappedAndRetried() {
        var attempts = 0
        val plugin = plugin(
            PinnedClients {
                attempts += 1
                if (attempts == 1) throw TrustPinError.UnsupportedDevice
                TestTls.transportClient()
            },
        )
        plugin.attach("a")
        server.enqueue(MockResponse().setBody("second time"))
        assertEquals("UNSUPPORTED_DEVICE", plugin.call("start", startArgs("a", 1)).code())
        assertEquals(0, plugin.activeRequests)
        assertNull(plugin.call("start", startArgs("a", 2)).value())
        assertEquals(200, (plugin.on("a", "head", 2).value() as Map<*, *>)["status"])
    }

    @Test
    fun badArgumentsAreRefused() {
        val plugin = plugin()
        plugin.attach("a")
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs("a", 1) + ("url" to "not a url")).code())
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs("a", 2) + ("headers" to listOf("odd"))).code())
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", mapOf("sessionToken" to "a", "requestId" to 3)).code())
        assertEquals("INVALID_ARGUMENTS", plugin.call("start", startArgs("a", 4) - "sessionToken").code())
        assertEquals("INVALID_ARGUMENTS", plugin.call("attach", mapOf("sessionToken" to "b")).code(), "root is required")
        assertEquals(0, plugin.activeRequests)
    }
}
