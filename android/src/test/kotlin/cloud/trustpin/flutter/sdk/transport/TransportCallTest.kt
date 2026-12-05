package cloud.trustpin.flutter.sdk.transport

import java.io.ByteArrayOutputStream
import java.net.ServerSocket
import java.util.zip.GZIPOutputStream
import kotlin.concurrent.thread
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import okio.Buffer

internal class TransportCallTest {

    private val servers = mutableListOf<MockWebServer>()
    private val clients = TestTls.clients()

    private fun https() = TestTls.httpsServer().also { servers += it }

    @AfterTest
    fun tearDown() {
        servers.forEach { it.shutdown() }
    }

    @Test
    fun streamsBodyWithBackpressure() {
        // A peer that accepts the connection and never reads: once the socket
        // buffers and the 256 KiB pipe are full, a write is not acknowledged.
        ServerSocket(0).use { stalled ->
            val peers = mutableListOf<java.net.Socket>()
            val acceptor = thread { runCatching { peers += stalled.accept() } }
            val call = startCall(
                clients,
                request("http://127.0.0.1:${stalled.localPort}/up", method = "POST", streamedBody = true),
            )
            val chunk = ByteArray(64 * 1024)
            var accepted = 0L
            var pending: RecordingReply? = null
            while (accepted < 64L * 1024 * 1024) {
                val write = RecordingReply()
                call.write(chunk, write)
                if (!write.answersWithin(1500)) {
                    pending = write
                    break
                }
                write.value()
                accepted += chunk.size
            }
            assertTrue(pending != null, "a write must wait once the peer stops reading ($accepted bytes accepted)")
            // The pending write is answered (with CANCELLED) when the call is cancelled.
            call.cancel()
            assertEquals("CANCELLED", pending.code())
            acceptor.join(2000)
            peers.forEach { it.close() }
        }

        // A reading peer gets every byte, in order.
        val server = https()
        server.enqueue(MockResponse().setBody("stored"))
        val call = startCall(
            clients,
            request(server.url("/up").toString(), method = "POST", streamedBody = true),
            id = 2,
        )
        val sent = ByteArrayOutputStream()
        repeat(20) { index ->
            val chunk = ByteArray(64 * 1024) { (it + index).toByte() }
            val write = RecordingReply()
            call.write(chunk, write)
            write.value()
            sent.write(chunk)
        }
        val finish = RecordingReply()
        call.finish(finish)
        finish.value()
        assertEquals(200, headOf(call)["status"])
        assertContentEquals(sent.toByteArray(), server.takeRequest().body.readByteArray())
        assertEquals("stored", String(readAll(call)))
    }

    @Test
    fun readReturnsNullAtEof() {
        val server = https()
        server.enqueue(MockResponse().setBody("hello"))
        var done = 0
        val call = TransportCall(1, clients.client(null, true), request(server.url("/").toString()), testExecutor) { done++ }
        call.start()

        assertEquals(200, headOf(call)["status"])
        val first = RecordingReply()
        call.read(65536, first)
        assertEquals("hello", String(first.value() as ByteArray))
        val end = RecordingReply()
        call.read(65536, end)
        assertNull(end.value())
        assertEquals(1, done, "the call leaves the request table at the end of the body")
    }

    @Test
    fun startReportsWhetherItEnqueued() {
        val server = https()
        server.enqueue(MockResponse().setBody("x"))
        val spec = request(server.url("/").toString())
        val live = TransportCall(1, clients.client(null, true), spec, testExecutor) {}
        assertEquals(true, live.start() as Any?, "a live call is enqueued")
        headOf(live)

        val cancelled = TransportCall(2, clients.client(null, true), spec, testExecutor) {}
        cancelled.cancel()
        assertEquals(false, cancelled.start() as Any?, "a cancelled call is not enqueued")
        assertEquals(1, server.requestCount)
    }

    @Test
    fun readHonoursMax() {
        val server = https()
        server.enqueue(MockResponse().setBody("0123456789"))
        val call = startCall(clients, request(server.url("/").toString()))
        headOf(call)
        assertEquals("0123456789", String(readAll(call, max = 3)))
    }

    @Test
    fun cancelMidBody() {
        val server = https()
        server.enqueue(
            MockResponse()
                .setBody(Buffer().write(ByteArray(4 * 1024 * 1024)))
                .throttleBody(1024, 5, java.util.concurrent.TimeUnit.SECONDS),
        )
        var done = 0
        val call = TransportCall(1, clients.client(null, true), request(server.url("/big").toString()), testExecutor) { done++ }
        call.start()
        headOf(call)

        // Read what has arrived until a read waits for bytes, then cancel.
        var waiting: RecordingReply
        var received = 0
        while (true) {
            waiting = RecordingReply()
            call.read(65536, waiting)
            if (!waiting.answersWithin(500)) break
            received += (waiting.value() as ByteArray).size
        }
        assertTrue(received in 1..4096, "the first throttled bytes arrive, then the body stalls ($received)")
        call.cancel()
        call.cancel() // idempotent
        assertEquals("CANCELLED", waiting.code())
        val after = RecordingReply()
        call.read(65536, after)
        assertEquals("CANCELLED", after.code())
        assertEquals(1, done)
    }

    @Test
    fun cancelBeforeHeadNeverYieldsAResponse() {
        val server = https()
        server.enqueue(MockResponse().setBody("late").setHeadersDelay(500, java.util.concurrent.TimeUnit.MILLISECONDS))
        val call = startCall(clients, request(server.url("/").toString()))
        val head = RecordingReply()
        call.head(head)
        call.cancel()
        assertEquals("CANCELLED", head.code())
    }

    @Test
    fun lostConnectionIsAnError() {
        val server = https()
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AT_START))
        val call = startCall(clients, request(server.url("/").toString()))
        assertEquals("CONNECTION_FAILED", headCode(call))
    }

    @Test
    fun multiValueHeadersKept() {
        val server = https()
        server.enqueue(
            MockResponse()
                .addHeader("Set-Cookie", "a=1; Expires=Wed, 21 Oct 2037 07:28:00 GMT")
                .addHeader("Set-Cookie", "b=2")
                .setBody("x"),
        )
        val call = startCall(
            clients,
            request(server.url("/").toString(), headers = listOf("X-Multi", "one", "X-Multi", "two", "X-Single", "s")),
        )
        val head = headOf(call)

        val received = server.takeRequest()
        assertEquals(listOf("one", "two"), received.headers.values("X-Multi"))
        assertEquals("s", received.getHeader("X-Single"))
        val flat = head["headers"] as List<*>
        val cookies = flat.chunked(2).filter { (it[0] as String).equals("set-cookie", true) }.map { it[1] }
        assertEquals(listOf("a=1; Expires=Wed, 21 Oct 2037 07:28:00 GMT", "b=2"), cookies)
    }

    @Test
    fun contentEncodingDroppedWhenDecoded() {
        val plain = "compressed body ".repeat(100).toByteArray()
        val gzipped = ByteArrayOutputStream().also { out -> GZIPOutputStream(out).use { it.write(plain) } }.toByteArray()
        val server = https()
        server.enqueue(
            MockResponse()
                .setHeader("Content-Encoding", "gzip")
                .setBody(Buffer().write(gzipped)),
        )
        val call = startCall(clients, request(server.url("/").toString()))
        val head = headOf(call)

        val names = (head["headers"] as List<*>).chunked(2).map { (it[0] as String).lowercase() }
        assertFalse("content-encoding" in names)
        assertFalse("content-length" in names)
        assertEquals(-1, head["contentLength"])
        assertContentEquals(plain, readAll(call))
    }

    @Test
    fun inlineBodyIsSent() {
        val server = https()
        server.enqueue(MockResponse().setResponseCode(201))
        val call = startCall(
            clients,
            request(server.url("/").toString(), method = "PUT", body = "payload".toByteArray(),
                headers = listOf("Content-Type", "text/plain")),
        )
        assertEquals(201, headOf(call)["status"])
        val received = server.takeRequest()
        assertEquals("payload", received.body.readUtf8())
        assertEquals("text/plain", received.getHeader("Content-Type"))
        assertEquals("7", received.getHeader("Content-Length"))
    }
}
