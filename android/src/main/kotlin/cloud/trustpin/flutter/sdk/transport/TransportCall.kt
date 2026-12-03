package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.flutter.sdk.ErrorCode
import java.io.IOException
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asExecutor
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.Buffer
import okio.BufferedSink
import okio.Pipe

/** One answer to one channel call. Implementations are called at most once. */
internal interface TransportReply {
    fun success(value: Any?)
    fun error(code: String, message: String)
}

/** The `start` arguments (plan 1.2). [headers] is flat: name, value, name, value. */
internal class TransportRequest(
    val method: String,
    val url: String,
    val headers: List<String>,
    val body: ByteArray?,
    val streamedBody: Boolean,
    val followRedirects: Boolean,
    val maxRedirects: Int,
)

/**
 * One transport request (plan 1.3): the OkHttp call, its streamed request body
 * and its response, driven by the channel calls `head`, `write`, `finish`,
 * `read` and `cancel`.
 *
 * - A streamed body is a one-shot [RequestBody] over a bounded [Pipe]
 *   (256 KiB): `write` is acknowledged once the pipe has taken the bytes, so
 *   Dart, which awaits each `write`, never has more than the pipe plus one
 *   chunk in flight.
 * - `read` reads from the response body on [io], never on the channel's
 *   serial queue; Dart issues it only while its stream wants data, so nothing
 *   is buffered here beyond one chunk.
 * - Fail closed: a failure, a refusal or a cancel is answered as an error to
 *   every pending and later call; a response is never delivered after one.
 *
 * [onDone] runs once, when the request leaves the table: at the end of the
 * body, at an error delivered to Dart, or at a cancel.
 */
internal class TransportCall(
    val requestId: Int,
    private val client: OkHttpClient,
    private val spec: TransportRequest,
    private val io: Executor = IO,
    private val onDone: (TransportCall) -> Unit,
) {
    constructor(
        requestId: Int,
        client: OkHttpClient,
        spec: TransportRequest,
        onDone: (TransportCall) -> Unit,
    ) : this(requestId, client, spec, IO, onDone)

    private val lock = Any()
    private val pipe: Pipe? = if (spec.streamedBody) Pipe(PIPE_SIZE) else null
    private var call: Call? = null
    private var response: Response? = null
    private var failure: Failure? = null
    private var cancelled = false
    private var pendingHead: TransportReply? = null
    private val done = AtomicBoolean(false)

    private class Failure(val code: String, val message: String)

    /**
     * Builds the request and enqueues it. Throws [IllegalArgumentException]
     * for a request OkHttp cannot express (URL, method, header or body).
     */
    fun start() {
        val request = buildRequest()
        val newCall = client.newCall(request)
        synchronized(lock) {
            if (cancelled) return
            call = newCall
        }
        newCall.enqueue(object : Callback {
            override fun onResponse(call: Call, response: Response) = onHead(response)
            override fun onFailure(call: Call, e: IOException) = onFailed(e)
        })
    }

    fun head(reply: TransportReply) {
        val once = OnceReply(reply)
        val answer: () -> Unit = synchronized(lock) {
            when {
                cancelled -> ({ once.cancelled() })
                failure != null -> failure!!.let { f -> { finish(); once.error(f.code, f.message) } }
                response != null -> response!!.let { r -> { once.success(headMap(r)) } }
                else -> {
                    pendingHead = once
                    return
                }
            }
        }
        answer()
    }

    fun write(chunk: ByteArray, reply: TransportReply) {
        val once = OnceReply(reply)
        val sink = pipe?.sink ?: return once.error(ErrorCode.INVALID_ARGUMENTS, "the request body is not streamed")
        terminal()?.let { return once.error(it.code, it.message) }
        io.execute {
            try {
                sink.write(Buffer().write(chunk), chunk.size.toLong())
                sink.flush()
                once.success(null)
            } catch (e: Exception) {
                val f = terminal() ?: Failure(ErrorCode.CONNECTION_FAILED, "the request body was not accepted")
                once.error(f.code, f.message)
            }
        }
    }

    fun finish(reply: TransportReply) {
        val once = OnceReply(reply)
        val sink = pipe?.sink ?: return once.error(ErrorCode.INVALID_ARGUMENTS, "the request body is not streamed")
        terminal()?.let { return once.error(it.code, it.message) }
        io.execute {
            try {
                sink.close()
                once.success(null)
            } catch (e: Exception) {
                val f = terminal() ?: Failure(ErrorCode.CONNECTION_FAILED, "the request body was not accepted")
                once.error(f.code, f.message)
            }
        }
    }

    fun read(max: Int, reply: TransportReply) {
        val once = OnceReply(reply)
        val source = synchronized(lock) {
            when {
                cancelled -> null
                failure != null -> null
                else -> response?.body?.source()
            }
        }
        if (source == null) {
            val f = terminal() ?: Failure(ErrorCode.CONNECTION_FAILED, "no response to read")
            return once.error(f.code, f.message)
        }
        val limit = if (max > 0) max.toLong() else DEFAULT_READ.toLong()
        io.execute {
            try {
                val buffer = Buffer()
                val count = source.read(buffer, limit)
                if (count == -1L) {
                    finish()
                    once.success(null)
                } else {
                    once.success(buffer.readByteArray())
                }
            } catch (e: Exception) {
                val f = synchronized(lock) {
                    if (cancelled) cancelledFailure else Failure(transportErrorCode(e), transportErrorMessage(e))
                }
                finish()
                once.error(f.code, f.message)
            }
        }
    }

    /** Cancels the request. Idempotent; pending and later calls are answered `CANCELLED`. */
    fun cancel() {
        val head: TransportReply?
        val toCancel: Call?
        synchronized(lock) {
            if (cancelled) return
            cancelled = true
            head = pendingHead
            pendingHead = null
            toCancel = call
        }
        toCancel?.cancel()
        finish()
        head?.error(ErrorCode.CANCELLED, cancelledFailure.message)
    }

    private fun onHead(received: Response) {
        val head: TransportReply?
        synchronized(lock) {
            if (cancelled) {
                received.close()
                return
            }
            response = received
            head = pendingHead
            pendingHead = null
        }
        head?.success(headMap(received))
    }

    private fun onFailed(e: IOException) {
        val head: TransportReply?
        val f: Failure
        synchronized(lock) {
            f = if (cancelled) cancelledFailure else Failure(transportErrorCode(e), transportErrorMessage(e))
            failure = f
            head = pendingHead
            pendingHead = null
        }
        // A write waiting for the pipe is answered with the failure.
        pipe?.cancel()
        if (head != null) {
            finish()
            head.error(f.code, f.message)
        }
    }

    private fun terminal(): Failure? = synchronized(lock) {
        if (cancelled) cancelledFailure else failure
    }

    /** Leaves the table once, and releases the pipe and the response. */
    private fun finish() {
        if (!done.compareAndSet(false, true)) return
        pipe?.cancel()
        synchronized(lock) { response }?.close()
        onDone(this)
    }

    private fun buildRequest(): Request {
        val builder = Request.Builder().url(spec.url)
        val headers = spec.headers
        require(headers.size % 2 == 0) { "headers must be name, value pairs" }
        for (i in headers.indices step 2) builder.addHeader(headers[i], headers[i + 1])
        val method = spec.method.uppercase()
        val body: RequestBody? = when {
            pipe != null -> PipeBody(pipe, declaredLength())
            spec.body != null && (spec.body.isNotEmpty() || method !in NO_BODY) -> spec.body.toRequestBody(null)
            else -> null
        }
        require(body == null || method !in NO_BODY) { "a $method request cannot carry a body" }
        val sent = body ?: if (method in REQUIRES_BODY) ByteArray(0).toRequestBody(null) else null
        builder.method(spec.method, sent)
        builder.tag(TransportCallState::class.java, TransportCallState(spec.followRedirects, spec.maxRedirects))
        return builder.build()
    }

    /** A Content-Length the app declared for its streamed body, or -1 (chunked). */
    private fun declaredLength(): Long {
        val headers = spec.headers
        for (i in headers.indices step 2) {
            if (headers[i].equals("Content-Length", ignoreCase = true)) {
                return headers[i + 1].trim().toLongOrNull()?.takeIf { it >= 0 } ?: -1
            }
        }
        return -1
    }

    /** A streamed request body: whatever Dart writes into the pipe, sent once. */
    private class PipeBody(private val pipe: Pipe, private val length: Long) : RequestBody() {
        override fun contentType(): MediaType? = null
        override fun contentLength(): Long = length
        override fun isOneShot(): Boolean = true
        override fun writeTo(sink: BufferedSink) {
            sink.writeAll(pipe.source)
        }
    }

    /** Guarantees a single answer per channel call, whichever path answers first. */
    private class OnceReply(private val reply: TransportReply) : TransportReply {
        private val answered = AtomicBoolean(false)
        override fun success(value: Any?) {
            if (answered.compareAndSet(false, true)) reply.success(value)
        }
        override fun error(code: String, message: String) {
            if (answered.compareAndSet(false, true)) reply.error(code, message)
        }
        fun cancelled() = error(ErrorCode.CANCELLED, cancelledFailure.message)
    }

    companion object {
        /** Request-body pipe: the most Dart can have written ahead of the network. */
        const val PIPE_SIZE = 256L * 1024
        const val DEFAULT_READ = 64 * 1024
        private val IO: Executor = Dispatchers.IO.asExecutor()
        private val cancelledFailure = Failure(ErrorCode.CANCELLED, "the request was cancelled")
        private val NO_BODY = setOf("GET", "HEAD")
        private val REQUIRES_BODY = setOf("POST", "PUT", "PATCH", "PROPPATCH", "REPORT")

        /** The `head` reply (plan 1.2). OkHttp already drops `Content-Encoding` and `Content-Length` when it decoded the body. */
        fun headMap(response: Response): Map<String, Any?> {
            val flat = ArrayList<String>(response.headers.size * 2)
            for (i in 0 until response.headers.size) {
                flat += response.headers.name(i)
                flat += response.headers.value(i)
            }
            val length = response.body?.contentLength() ?: -1L
            return mapOf(
                "status" to response.code,
                "reason" to response.message,
                "headers" to flat,
                "url" to response.request.url.toString(),
                "redirects" to redirects(response),
                "contentLength" to if (length in Int.MIN_VALUE..Int.MAX_VALUE) length.toInt() else length,
            )
        }

        /** `{status, method, url}` per redirect followed, oldest first: the next hop's method and URL. */
        private fun redirects(response: Response): List<Map<String, Any>> {
            val hops = generateSequence(response) { it.priorResponse }.toList().asReversed()
            return (0 until hops.size - 1)
                .filter { hops[it].isRedirect }
                .map { i ->
                    mapOf(
                        "status" to hops[i].code,
                        "method" to hops[i + 1].request.method,
                        "url" to hops[i + 1].request.url.toString(),
                    )
                }
        }
    }
}
