package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.flutter.sdk.ErrorCode
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.util.concurrent.LinkedTransferQueue
import java.util.concurrent.RejectedExecutionException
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
 * the root isolate's, and answers the token's run (a number that grows with
 * each hot restart). A background attach cancels nothing. A root attach
 * with a new token is a hot restart: the requests of every earlier session
 * of the previous run (its root and the background isolates attached while
 * it was root) are cancelled and those tokens can start nothing more.
 * Background sessions attached before the first root attach belong to the
 * new run and are kept. Limit (debug only): a background isolate that
 * attaches after a hot restart but before the new root isolate's first
 * request counts as the previous run's.
 *
 * **Session detach.** A background isolate sends `detach` when it has no
 * request left, and the session leaves the table, so isolates that come and
 * go do not grow it. Only a session without a request in the table is
 * dropped, and never the root's: `detach` cancels nothing. The isolate's
 * next request attaches again with the run it was given; a run that is not
 * the current one (a hot restart happened meanwhile) is answered `CANCELLED`.
 *
 * **Limits.** At most [maxInFlight] requests per engine; a `start` above it
 * fails with `TOO_MANY_REQUESTS`. Each request has at most two blocking
 * operations at a time (a body write or finish, and a body read, each
 * awaited by Dart), so at most `2 * maxInFlight` blocking tasks run at once
 * and the executor's `2 * maxInFlight` threads never starve a request. Every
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
    /**
     * Runs between the table insert and the enqueue of a `start`. Tests
     * only: production passes nothing (a no-op) and nothing can set it later.
     */
    private val beforeEnqueue: () -> Unit = {},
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

    /** Attached tokens, each with its run. */
    private val sessions = HashMap<String, Int>()
    private var rootToken: String? = null

    /** The current run: 0 before the first root attach, then one more per hot restart. */
    private var run = 0

    /** The run a background session joins now: before any root, the first root's. */
    private val joinRun: Int get() = maxOf(run, 1)
    private var closed = false
    private var channel: MethodChannel? = null

    private val executor: ThreadPoolExecutor = newTransportExecutor(2 * maxInFlight)

    /** Requests in this engine's table (tests). */
    val activeRequests: Int get() = synchronized(lock) { calls.size }

    /** Attached sessions (tests). */
    val sessionCount: Int get() = synchronized(lock) { sessions.size }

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
                "detach" -> detachSession(call, reply)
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
        val priorRun = (call.argument<Any?>("run") as? Number)?.toInt()
        var answer = 0
        val stale = synchronized(lock) {
            if (closed) {
                reply.error(ErrorCode.CANCELLED, "the engine is detached")
                return
            }
            if (!root) {
                val known = sessions[token]
                if (known == null) {
                    // A session coming back after its detach keeps its run.
                    if (priorRun != null && priorRun != joinRun) {
                        reply.error(ErrorCode.CANCELLED, "the session belongs to an earlier run")
                        return
                    }
                    sessions[token] = joinRun
                }
                answer = sessions.getValue(token)
                return@synchronized emptyList()
            }
            if (token == rootToken) {
                answer = run
                return@synchronized emptyList()
            }
            val first = rootToken == null
            rootToken = token
            run += 1
            answer = run
            sessions[token] = run
            // Background sessions attached before the first root have this run.
            if (first) return@synchronized emptyList()
            // Hot restart: every session of an earlier run is stale.
            val staleTokens = sessions.filterValues { it < run }.keys
            sessions.keys.removeAll(staleTokens)
            val staleKeys = calls.keys.filter { it.token in staleTokens }
            staleKeys.mapNotNull { calls.remove(it) }
        }
        for (entry in stale) entry.call.cancel()
        reply.success(answer)
    }

    /** Drops an idle background session from the table; cancels nothing. */
    private fun detachSession(call: MethodCall, reply: TransportReply) {
        val token = call.requireArg<String>("sessionToken")
        synchronized(lock) {
            if (token != rootToken && calls.keys.none { it.token == token }) sessions.remove(token)
        }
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
        beforeEnqueue()
        val enqueued = try {
            transportCall.start()
        } catch (e: IllegalArgumentException) {
            synchronized(lock) { calls.remove(key, entry) }
            transportCall.cancel()
            reply.error(ErrorCode.INVALID_ARGUMENTS, e.message ?: "invalid request")
            return
        }
        if (!enqueued) {
            // Cancelled between the insert and the enqueue (a detach, a restart).
            synchronized(lock) { calls.remove(key, entry) }
            reply.error(ErrorCode.CANCELLED, "request cancelled")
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
 * The transport's own executor for blocking body I/O, never a shared
 * dispatcher: stalled transfers cannot starve the app's other I/O, and the
 * app's I/O cannot starve them.
 *
 * A task goes to an idle thread when there is one; otherwise a new daemon
 * thread (named [TransportPlugin.THREAD_PREFIX]) is created, up to
 * [maxThreads]. Idle threads retire after [keepAliveMillis]. With every
 * thread busy a task waits for the next free one: the in-flight cap keeps
 * blocking tasks within [maxThreads], so a waiting task only waits for a
 * task that is finishing. A stopped executor refuses work.
 */
internal fun newTransportExecutor(maxThreads: Int, keepAliveMillis: Long = 30_000): ThreadPoolExecutor {
    val count = AtomicInteger()
    val factory = ThreadFactory { runnable ->
        Thread(runnable, TransportPlugin.THREAD_PREFIX + count.incrementAndGet()).apply { isDaemon = true }
    }
    val queue = HandOffQueue()
    return ThreadPoolExecutor(0, maxThreads, keepAliveMillis, TimeUnit.MILLISECONDS, queue, factory) { task, pool ->
        // Every thread is busy: wait for the next free one.
        if (pool.isShutdown) throw RejectedExecutionException("the transport executor is stopped")
        queue.enqueue(task)
        if (pool.isShutdown && queue.remove(task)) {
            throw RejectedExecutionException("the transport executor is stopped")
        }
        // Every thread may have retired since they were found busy (this
        // caller stalled past the keep-alive): a queued task needs a thread.
        if (pool.poolSize == 0 && queue.remove(task)) pool.execute(task)
    }
}

/**
 * The executor's queue: `offer` hands a task only to a thread already
 * waiting for work, so the pool grows instead of queueing while below its
 * maximum; at the maximum the executor's rejection handler queues it.
 */
private class HandOffQueue : LinkedTransferQueue<Runnable>() {
    override fun offer(e: Runnable): Boolean = tryTransfer(e)

    fun enqueue(task: Runnable) {
        super.offer(task)
    }
}
