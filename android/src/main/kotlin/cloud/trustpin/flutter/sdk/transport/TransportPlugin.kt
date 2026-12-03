package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.flutter.sdk.ErrorCode
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.util.concurrent.ExecutorService
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** Channel of the native HTTP transport (plan 1.2). */
internal const val TRANSPORT_CHANNEL_NAME = "cloud.trustpin.sdk.flutter/transport"

/**
 * One engine's side of the transport channel: dispatch, and this engine's
 * request table over the process-wide [PinnedClients] (plan 1.3).
 *
 * Calls arrive on a background task queue (serial). Nothing here blocks it:
 * request-body writes and response-body reads run on this engine's own
 * bounded executor, never on a shared dispatcher.
 *
 * **Sessions.** Every call carries the Dart session token (one per isolate)
 * and the table is keyed by (token, requestId): two isolates on one engine
 * never reach each other's requests. A call whose (token, id) is not in the
 * table fails with `INVALID_ARGUMENTS` and touches nothing; `cancel` answers
 * `null` (idempotent).
 *
 * **Attach.** `attach` registers a token, with `root` saying whether it is
 * the root isolate's. A background attach cancels nothing. A root attach
 * with a new token is a hot restart: the requests of every earlier session
 * of the previous run (its root and the background isolates attached while
 * it was root) are cancelled and those tokens can start nothing more.
 * Background sessions attached before the first root attach belong to the
 * new run and are kept. Limit (debug only): a background isolate that
 * attaches after a hot restart but before the new root isolate's first
 * request counts as the previous run's.
 *
 * **Limits.** At most [maxInFlight] requests per engine; a `start` above it
 * fails with `TOO_MANY_REQUESTS`. Each request has at most two blocking
 * operations at a time (a body write and a body read, each awaited by Dart),
 * so the executor's `2 * maxInFlight` threads never starve a request. Every
 * blocking wait ends with its request's cancel (the pipe is cancelled, the
 * call is cancelled), and engine detach cancels everything and stops the
 * executor.
 *
 * **Detach.** [unregister] closes the table: a `start` arriving later (or
 * racing it) is answered `CANCELLED` and leaves no entry.
 */
internal class TransportPlugin(
    private val clients: PinnedClients = PinnedClients.shared,
    private val maxInFlight: Int = MAX_IN_FLIGHT,
) : MethodChannel.MethodCallHandler {

    companion object {
        /** Requests one engine may have in flight. */
        const val MAX_IN_FLIGHT = 128
        const val THREAD_PREFIX = "TrustPin-transport-"
    }

    private data class Key(val token: String, val id: Int)

    private class Entry(val call: TransportCall)

    /** Guards [calls], [sessions], [rootToken] and [closed]. */
    private val lock = Any()
    private val calls = HashMap<Key, Entry>()

    /** Attached tokens, each with the root token of its run (null: no root attached yet). */
    private val sessions = HashMap<String, String?>()
    private var rootToken: String? = null
    private var closed = false
    private var channel: MethodChannel? = null

    private val executor: ExecutorService = newTransportExecutor(2 * maxInFlight)

    /** Requests in this engine's table (tests). */
    val activeRequests: Int get() = synchronized(lock) { calls.size }

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(
            messenger,
            TRANSPORT_CHANNEL_NAME,
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).also { it.setMethodCallHandler(this) }
    }

    /** Engine detach: closes the table, cancels every request, stops the executor. */
    fun unregister() {
        channel?.setMethodCallHandler(null)
        channel = null
        val all = synchronized(lock) {
            closed = true
            sessions.clear()
            calls.values.toList().also { calls.clear() }
        }
        for (entry in all) entry.call.cancel()
        executor.shutdownNow()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        handle(call, object : TransportReply {
            override fun success(value: Any?) = result.success(value)
            override fun error(code: String, message: String) = result.error(code, message, null)
        })
    }

    fun handle(call: MethodCall, reply: TransportReply) {
        try {
            when (call.method) {
                "attach" -> attach(call, reply)
                "start" -> start(call, reply)
                "write" -> find(call, reply)?.write(call.requireArg<ByteArray>("chunk"), reply)
                "finish" -> find(call, reply)?.finish(reply)
                "head" -> find(call, reply)?.head(reply)
                "read" -> find(call, reply)?.read(
                    call.argument<Number>("max")?.toInt() ?: TransportCall.DEFAULT_READ,
                    reply,
                )
                "cancel" -> {
                    val key = call.key()
                    synchronized(lock) { calls.remove(key) }?.call?.cancel()
                    reply.success(null)
                }
                else -> reply.error(ErrorCode.INVALID_ARGUMENTS, "unknown transport call")
            }
        } catch (e: BadArgument) {
            reply.error(ErrorCode.INVALID_ARGUMENTS, e.message ?: "invalid arguments")
        }
    }

    private fun attach(call: MethodCall, reply: TransportReply) {
        val token = call.requireArg<String>("sessionToken")
        val root = call.requireArg<Boolean>("root")
        val stale = synchronized(lock) {
            if (closed) {
                reply.error(ErrorCode.CANCELLED, "the engine is detached")
                return
            }
            if (!root) {
                if (token !in sessions) sessions[token] = rootToken
                return@synchronized emptyList()
            }
            if (token == rootToken) return@synchronized emptyList()
            val previous = rootToken
            rootToken = token
            // Background sessions attached before any root are this run's.
            for ((t, run) in sessions.entries) if (run == null) sessions[t] = token
            sessions[token] = token
            if (previous == null) return@synchronized emptyList()
            // Hot restart: every session of the previous run is stale.
            val staleTokens = sessions.filterValues { it == previous }.keys
            sessions.keys.removeAll(staleTokens)
            val staleKeys = calls.keys.filter { it.token in staleTokens }
            staleKeys.mapNotNull { calls.remove(it) }
        }
        for (entry in stale) entry.call.cancel()
        reply.success(null)
    }

    private fun start(call: MethodCall, reply: TransportReply) {
        val key = call.key()
        val spec = TransportRequest(
            method = call.requireArg("method"),
            url = call.requireArg("url"),
            headers = call.requireArg<List<*>>("headers").map { it as? String ?: throw BadArgument("headers") },
            body = call.argument<ByteArray>("body"),
            streamedBody = call.argument<Boolean>("streamedBody") ?: false,
            followRedirects = call.argument<Boolean>("followRedirects") ?: true,
            maxRedirects = call.argument<Number>("maxRedirects")?.toInt() ?: 5,
        )
        // Refusals that need no client first: nothing is created for them.
        admission(key)?.let { (code, message) -> return reply.error(code, message) }

        val client = try {
            clients.client(call.argument<String>("instanceId"), spec.followRedirects)
        } catch (e: Exception) {
            reply.error(transportErrorCode(e), transportErrorMessage(e))
            return
        }
        lateinit var entry: Entry
        val transportCall = TransportCall(key.id, client, spec, executor) {
            synchronized(lock) { calls.remove(key, entry) }
        }
        entry = Entry(transportCall)
        // Checked again and inserted atomically: a detach, a restart or
        // another start may have happened since.
        synchronized(lock) {
            admissionLocked(key)?.let { (code, message) ->
                transportCall.cancel()
                return reply.error(code, message)
            }
            calls[key] = entry
        }
        try {
            transportCall.start()
        } catch (e: IllegalArgumentException) {
            synchronized(lock) { calls.remove(key, entry) }
            transportCall.cancel()
            reply.error(ErrorCode.INVALID_ARGUMENTS, e.message ?: "invalid request")
            return
        }
        reply.success(null)
    }

    private fun admission(key: Key): Pair<String, String>? = synchronized(lock) { admissionLocked(key) }

    /** Why [key] cannot start now, or null. Call with [lock] held. */
    private fun admissionLocked(key: Key): Pair<String, String>? = when {
        closed -> ErrorCode.CANCELLED to "the engine is detached"
        key.token !in sessions -> ErrorCode.INVALID_ARGUMENTS to "the session is not attached"
        calls.containsKey(key) -> ErrorCode.INVALID_ARGUMENTS to "requestId in use"
        calls.size >= maxInFlight -> ErrorCode.TOO_MANY_REQUESTS to
            "too many requests in flight ($maxInFlight); retry when one ends"
        else -> null
    }

    private fun find(call: MethodCall, reply: TransportReply): TransportCall? {
        val key = call.key()
        val entry = synchronized(lock) { calls[key] }
        if (entry == null) reply.error(ErrorCode.INVALID_ARGUMENTS, "no such request in this session")
        return entry?.call
    }

    private class BadArgument(message: String) : Exception(message)

    private fun MethodCall.key(): Key = Key(
        requireArg("sessionToken"),
        (argument<Any?>("requestId") as? Number)?.toInt() ?: throw BadArgument("requestId"),
    )

    private inline fun <reified T> MethodCall.requireArg(key: String): T =
        argument<Any?>(key) as? T ?: throw BadArgument(key)
}

/**
 * The transport's own executor for blocking body I/O: [threads] daemon
 * threads named [TransportPlugin.THREAD_PREFIX], created on demand and
 * retired after 30 s idle. Never a shared dispatcher, so stalled transfers
 * cannot starve the app's other I/O, and the app's I/O cannot starve them.
 */
internal fun newTransportExecutor(threads: Int): ExecutorService {
    val count = AtomicInteger()
    val factory = ThreadFactory { runnable ->
        Thread(runnable, TransportPlugin.THREAD_PREFIX + count.incrementAndGet()).apply { isDaemon = true }
    }
    return ThreadPoolExecutor(threads, threads, 30, TimeUnit.SECONDS, LinkedBlockingQueue(), factory)
        .apply { allowCoreThreadTimeOut(true) }
}
