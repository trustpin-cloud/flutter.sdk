package cloud.trustpin.flutter.sdk.transport

import java.net.InetAddress
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate

/**
 * Test TLS material: one certificate for every name a [MockWebServer] URL can
 * carry, a server side and a client side that trusts it. No TrustPin: the
 * transport's client factory is injected, so tests build the transport's base
 * client with this trust instead of `trustPin()`.
 */
internal object TestTls {
    private val held: HeldCertificate = HeldCertificate.Builder()
        .addSubjectAlternativeName("localhost")
        .addSubjectAlternativeName("127.0.0.1")
        .addSubjectAlternativeName(InetAddress.getByName("localhost").canonicalHostName)
        .build()

    val server: HandshakeCertificates = HandshakeCertificates.Builder().heldCertificate(held).build()
    val client: HandshakeCertificates = HandshakeCertificates.Builder()
        .addTrustedCertificate(held.certificate)
        .build()

    fun httpsServer(): MockWebServer = MockWebServer().apply {
        useHttps(server.sslSocketFactory(), false)
        start()
    }

    fun httpServer(): MockWebServer = MockWebServer().apply { start() }

    /** The transport's base client as production builds it, with test trust in place of `trustPin()`. */
    fun transportClient(): OkHttpClient = transportClientBuilder()
        .sslSocketFactory(client.sslSocketFactory(), client.trustManager)
        .build()

    fun clients(): PinnedClients = PinnedClients { transportClient() }
}

/** A [TransportReply] that records its single answer. */
internal class RecordingReply : TransportReply {
    private val answer = CompletableFuture<Pair<String?, Any?>>()

    /** The name of the thread that answered. */
    @Volatile var thread: String = ""
        private set

    override fun success(value: Any?) {
        thread = Thread.currentThread().name
        check(answer.complete(null to value)) { "replied twice" }
    }

    override fun error(code: String, message: String) {
        thread = Thread.currentThread().name
        check(answer.complete(code to message)) { "replied twice" }
    }

    val isDone: Boolean get() = answer.isDone

    /** The value of a success; fails when the reply was an error. */
    fun value(seconds: Long = 10): Any? {
        val (code, value) = answer.get(seconds, TimeUnit.SECONDS)
        check(code == null) { "expected success, got error $code: $value" }
        return value
    }

    /** The code of an error; fails when the reply was a success. */
    fun code(seconds: Long = 10): String {
        val (code, value) = answer.get(seconds, TimeUnit.SECONDS)
        checkNotNull(code) { "expected an error, got success $value" }
        return code
    }

    /** Whether an answer arrives within [millis]. */
    fun answersWithin(millis: Long): Boolean = try {
        answer.get(millis, TimeUnit.MILLISECONDS)
        true
    } catch (_: TimeoutException) {
        false
    }
}

/** The executor of calls started outside a [TransportPlugin]. */
internal val testExecutor = newTransportExecutor(64)

internal fun request(
    url: String,
    method: String = "GET",
    headers: List<String> = emptyList(),
    body: ByteArray? = null,
    streamedBody: Boolean = false,
    followRedirects: Boolean = true,
    maxRedirects: Int = 5,
) = TransportRequest(method, url, headers, body, streamedBody, followRedirects, maxRedirects)

/** Starts [spec] on a new [TransportCall] over [clients] and returns it. */
internal fun startCall(clients: PinnedClients, spec: TransportRequest, id: Int = 1): TransportCall {
    val call = TransportCall(id, clients.client(null, spec.followRedirects), spec, testExecutor) {}
    call.start()
    return call
}

@Suppress("UNCHECKED_CAST")
internal fun headOf(call: TransportCall): Map<String, Any?> {
    val reply = RecordingReply()
    call.head(reply)
    return reply.value() as Map<String, Any?>
}

internal fun headCode(call: TransportCall): String {
    val reply = RecordingReply()
    call.head(reply)
    return reply.code()
}

/** Reads the whole body through `read`, until the null that marks its end. */
internal fun readAll(call: TransportCall, max: Int = 65536): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    while (true) {
        val reply = RecordingReply()
        call.read(max, reply)
        val chunk = reply.value() as ByteArray? ?: return out.toByteArray()
        check(chunk.size <= max)
        out.write(chunk)
    }
}
