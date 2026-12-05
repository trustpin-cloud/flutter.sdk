package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.flutter.sdk.ErrorCode
import okhttp3.HttpUrl
import okhttp3.Interceptor
import okhttp3.Request
import okhttp3.Response

/**
 * Per-call state of [TransportRedirectGuard], carried as a request tag.
 * OkHttp builds every redirect follow-up with `request.newBuilder()`, which
 * copies the tags, so all hops of one call share this object.
 */
internal class TransportCallState(val followRedirects: Boolean, val maxRedirects: Int) {
    /** Redirect responses seen so far, each one about to be followed. */
    var redirects = 0
    /** Whether any hop so far was `https`. */
    var sawHttps = false
    /** The URL of the previous hop. */
    var previousUrl: HttpUrl? = null
    /** Set once a hop left its predecessor's origin; credentials stay off from then on. */
    var dropCredentials = false
}

/**
 * The transport's network interceptor (plan 1.2, AM-242), added before
 * `trustPin()`, so it runs first on every hop: after the connection is chosen
 * and before anything is written on it.
 *
 * On each hop it refuses, with a [TransportException]:
 * - an `http` hop after any `https` hop (`INSECURE_REDIRECT`);
 * - a connection opened for another host (`HANDSHAKE_REJECTED`; the same check
 *   as TrustPin's connection guard, made here so the code is exact).
 *
 * On a hop to another origin that is not a subdomain of the previous one,
 * `Authorization`, `Cookie` and `Cookie2` are removed, for that hop and every
 * later one (the 7.x `headersForHop` rule).
 *
 * On a redirect response that OkHttp is about to follow, it refuses, before
 * any connection to the next hop is made:
 * - a redirect beyond `maxRedirects` (`REDIRECT_LIMIT`);
 * - a redirect from an `https` chain to an `http` URL (`INSECURE_REDIRECT`);
 * - a 307 or 308 of a streamed (one-shot) body, which OkHttp cannot replay
 *   (`BODY_NOT_REPLAYABLE`).
 *
 * A request without a [TransportCallState] tag is refused: only the
 * transport builds requests for these clients.
 */
internal class TransportRedirectGuard : Interceptor {

    override fun intercept(chain: Interceptor.Chain): Response {
        val request = chain.request()
        val state = request.tag(TransportCallState::class.java)
            ?: throw TransportException(ErrorCode.CONNECTION_FAILED, "request not built by the transport")
        val url = request.url

        val dropCredentials = synchronized(state) {
            if (!url.isHttps && state.sawHttps) {
                throw TransportException(ErrorCode.INSECURE_REDIRECT, "redirect from https to http refused")
            }
            val connectionHost = chain.connection()?.route()?.address?.url?.host
            if (connectionHost != null && connectionHost != url.host) {
                throw TransportException(ErrorCode.HANDSHAKE_REJECTED, "connection opened for another host")
            }
            val previous = state.previousUrl
            if (previous != null && !isSameOriginOrSubdomain(url, previous)) state.dropCredentials = true
            if (url.isHttps) state.sawHttps = true
            state.previousUrl = url
            state.dropCredentials
        }

        val outgoing = if (dropCredentials) withoutCredentials(request) else request
        val response = chain.proceed(outgoing)
        if (!state.followRedirects || !response.isRedirect) return response
        val next = response.header("Location")?.let { url.resolve(it) } ?: return response

        val refusal = synchronized(state) {
            when {
                state.redirects >= state.maxRedirects ->
                    TransportException(ErrorCode.REDIRECT_LIMIT, "redirect limit exceeded")
                !next.isHttps && state.sawHttps ->
                    TransportException(ErrorCode.INSECURE_REDIRECT, "redirect from https to http refused")
                (response.code == 307 || response.code == 308) && request.body?.isOneShot() == true ->
                    TransportException(ErrorCode.BODY_NOT_REPLAYABLE, "a streamed body cannot be sent again")
                else -> {
                    state.redirects += 1
                    null
                }
            }
        }
        if (refusal != null) {
            response.close()
            throw refusal
        }
        return response
    }

    private fun withoutCredentials(request: Request): Request = request.newBuilder()
        .removeHeader("Authorization")
        .removeHeader("Cookie")
        .removeHeader("Cookie2")
        .build()

    /** As `dart:io`: same scheme and port, and the same host or a subdomain of it. */
    private fun isSameOriginOrSubdomain(to: HttpUrl, from: HttpUrl): Boolean =
        to.scheme == from.scheme &&
            to.port == from.port &&
            (to.host == from.host || to.host.endsWith("." + from.host))
}
