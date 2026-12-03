package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.flutter.sdk.ErrorCode
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.util.concurrent.ConcurrentHashMap

/** Channel of the native HTTP transport (plan 1.2). */
internal const val TRANSPORT_CHANNEL_NAME = "cloud.trustpin.sdk.flutter/transport"

/**
 * One engine's side of the transport channel: dispatch, and this engine's
 * request table over the process-wide [PinnedClients] (plan 1.3).
 *
 * Calls arrive on a background task queue (serial). Nothing here blocks it:
 * request-body writes and response-body reads run on the IO dispatcher.
 *
 * - `attach` records the Dart session token and cancels every request of this
 *   engine started under another token (a hot restart).
 * - Engine detach ([cancelAll]) cancels every request of this engine.
 * - A request leaves the table at the end of its body, at an error delivered
 *   to Dart, or at its cancel. A call for a request that is not in the table
 *   is answered `CANCELLED`; `cancel` itself answers `null`.
 */
internal class TransportPlugin(
    private val clients: PinnedClients = PinnedClients.shared,
) : MethodChannel.MethodCallHandler {

    private class Entry(val token: String?, val call: TransportCall)

    private val calls = ConcurrentHashMap<Int, Entry>()
    @Volatile private var sessionToken: String? = null
    private var channel: MethodChannel? = null

    /** Requests in this engine's table (tests). */
    val activeRequests: Int get() = calls.size

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(
            messenger,
            TRANSPORT_CHANNEL_NAME,
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).also { it.setMethodCallHandler(this) }
    }

    fun unregister() {
        channel?.setMethodCallHandler(null)
        channel = null
        cancelAll()
    }

    /** Cancels every request of this engine. */
    fun cancelAll() {
        for (entry in calls.values) entry.call.cancel()
        calls.clear()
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
                    calls.remove(call.requestId())?.call?.cancel()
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
        sessionToken = token
        for ((id, entry) in calls) {
            if (entry.token != token && calls.remove(id, entry)) entry.call.cancel()
        }
        reply.success(null)
    }

    private fun start(call: MethodCall, reply: TransportReply) {
        val id = call.requestId()
        val spec = TransportRequest(
            method = call.requireArg("method"),
            url = call.requireArg("url"),
            headers = call.requireArg<List<*>>("headers").map { it as? String ?: throw BadArgument("headers") },
            body = call.argument<ByteArray>("body"),
            streamedBody = call.argument<Boolean>("streamedBody") ?: false,
            followRedirects = call.argument<Boolean>("followRedirects") ?: true,
            maxRedirects = call.argument<Number>("maxRedirects")?.toInt() ?: 5,
        )
        if (calls.containsKey(id)) throw BadArgument("requestId in use")

        val client = try {
            clients.client(call.argument<String>("instanceId"), spec.followRedirects)
        } catch (e: Exception) {
            reply.error(transportErrorCode(e), transportErrorMessage(e))
            return
        }
        lateinit var entry: Entry
        val transportCall = TransportCall(id, client, spec) { calls.remove(id, entry) }
        entry = Entry(sessionToken, transportCall)
        calls[id] = entry
        try {
            transportCall.start()
        } catch (e: IllegalArgumentException) {
            calls.remove(id, entry)
            transportCall.cancel()
            reply.error(ErrorCode.INVALID_ARGUMENTS, e.message ?: "invalid request")
            return
        }
        reply.success(null)
    }

    private fun find(call: MethodCall, reply: TransportReply): TransportCall? {
        val entry = calls[call.requestId()]
        if (entry == null) reply.error(ErrorCode.CANCELLED, "the request is no longer active")
        return entry?.call
    }

    private class BadArgument(message: String) : Exception(message)

    private fun MethodCall.requestId(): Int =
        (argument<Any?>("requestId") as? Number)?.toInt() ?: throw BadArgument("requestId")

    private inline fun <reified T> MethodCall.requireArg(key: String): T =
        argument<Any?>(key) as? T ?: throw BadArgument(key)
}
