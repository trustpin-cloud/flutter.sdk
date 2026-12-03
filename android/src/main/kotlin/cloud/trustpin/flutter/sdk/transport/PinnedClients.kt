package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.kotlin.sdk.TrustPin
import cloud.trustpin.kotlin.sdk.TrustPinError
import cloud.trustpin.kotlin.sdk.okhttp.trustPin
import java.util.concurrent.TimeUnit
import okhttp3.ConnectionPool
import okhttp3.Dispatcher
import okhttp3.OkHttpClient

/**
 * The transport's pinned clients: one [OkHttpClient] per TrustPin instance id,
 * process-wide, created on the first request of that instance (plan 1.3).
 *
 * For each instance there are two clients built from one pinned base: the base
 * itself, which follows redirects, and `newBuilder().followRedirects(false)`,
 * which shares its pool, TLS pair and interceptors. Instances never share a
 * client, a pool or a dispatcher.
 *
 * A [factory] failure (`UnsupportedDevice`, `SSLContextSetupFailed`) is thrown
 * to the request that asked and nothing is stored, so the next request tries
 * again. [factory] is injectable: tests pass a client without TrustPin.
 */
internal class PinnedClients(private val factory: (String?) -> OkHttpClient) {

    private class ClientPair(val follow: OkHttpClient) {
        val noFollow: OkHttpClient = follow.newBuilder().followRedirects(false).build()
    }

    private val byInstance = HashMap<String, ClientPair>()

    fun client(instanceId: String?, followRedirects: Boolean): OkHttpClient {
        val key = instanceId?.takeIf { it.isNotEmpty() } ?: DEFAULT_KEY
        val pair = synchronized(byInstance) {
            byInstance[key] ?: ClientPair(factory(instanceId)).also { byInstance[key] = it }
        }
        return if (followRedirects) pair.follow else pair.noFollow
    }

    companion object {
        private const val DEFAULT_KEY = "\u0000default"

        /** The production clients: [transportClientBuilder] pinned with `trustPin(instance)`. */
        val shared = PinnedClients { id -> transportClientBuilder().trustPin(transportInstance(id)).build() }
    }
}

/**
 * The transport's base client builder, before `trustPin()`: no timeouts of its
 * own (Dart enforces Dio's), its own pool and dispatcher, no cookie jar and no
 * cache (the defaults), redirects followed through [TransportRedirectGuard].
 * Everything is set here, before `trustPin()`; nothing calls
 * `sslSocketFactory` or `hostnameVerifier` after it.
 */
internal fun transportClientBuilder(): OkHttpClient.Builder = OkHttpClient.Builder()
    .connectTimeout(0, TimeUnit.MILLISECONDS)
    .readTimeout(0, TimeUnit.MILLISECONDS)
    .writeTimeout(0, TimeUnit.MILLISECONDS)
    .callTimeout(0, TimeUnit.MILLISECONDS)
    .connectionPool(ConnectionPool())
    .dispatcher(
        Dispatcher().apply {
            // Dart's HttpClient has no per-host cap; long-lived streams to one
            // host must not queue behind OkHttp's default of 5.
            maxRequests = 64
            maxRequestsPerHost = 64
        },
    )
    .followRedirects(true)
    .followSslRedirects(true)
    .addNetworkInterceptor(TransportRedirectGuard())

/**
 * The native instance a transport request routes to: [TrustPin.default] for
 * no id, otherwise exactly `TrustPin.instance(id)`. An id the SDK refuses
 * (`"default"`, blank, outside `[a-zA-Z0-9._-]`; an [IllegalArgumentException]
 * on Android) fails with [TrustPinError.InvalidProjectConfig], as Swift's
 * `TrustPin.instance(id:)` does, so both platforms report
 * `INVALID_PROJECT_CONFIG` and neither falls back to the default instance.
 */
internal fun transportInstance(id: String?): TrustPin {
    if (id.isNullOrEmpty()) return TrustPin.default
    return try {
        TrustPin.instance(id)
    } catch (_: IllegalArgumentException) {
        throw TrustPinError.InvalidProjectConfig
    }
}
