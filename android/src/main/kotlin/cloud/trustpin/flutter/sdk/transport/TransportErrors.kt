package cloud.trustpin.flutter.sdk.transport

import cloud.trustpin.flutter.sdk.ErrorCode
import cloud.trustpin.flutter.sdk.mapTrustPinError
import cloud.trustpin.kotlin.sdk.TrustPinError
import java.net.ProtocolException
import java.security.cert.CertificateException
import javax.net.ssl.SSLPeerUnverifiedException

/**
 * A request the transport refuses by itself ([TransportRedirectGuard]), with
 * the code Dart receives. A [ProtocolException], so OkHttp never retries the
 * request on another route after it.
 */
internal class TransportException(val code: String, message: String) : ProtocolException(message)

/**
 * The message `TrustPinConnectionGuard` (trustpin-okhttp) fails a request with
 * when the connection chosen for it was opened for another host. The guard
 * class is internal to the adapter; [TransportRedirectGuard] makes the same
 * check first, so this match is a second line only.
 */
private const val CONNECTION_GUARD_MESSAGE = "a connection opened for another host cannot carry this request"

/** OkHttp's own follow-up limit (20), reached only when `maxRedirects` is above it. */
private const val OKHTTP_FOLLOW_UP_LIMIT = "Too many follow-up requests"

/**
 * The code sent to Dart for a failed transport request (plan 1.2, "Errors").
 *
 * The causes of [error] are walked, with the exceptions OkHttp keeps as
 * suppressed (earlier attempts of the same call), most specific first:
 *
 * 1. a [TransportException]: its code;
 * 2. a [TrustPinError]: [mapTrustPinError] (exhaustive, no `else`);
 * 3. a [CertificateException] (the client's only trust manager is TrustPin's,
 *    so it comes from TrustPin) or a hostname refusal: `HANDSHAKE_REJECTED`;
 * 4. TrustPin's connection guard: `HANDSHAKE_REJECTED`;
 * 5. OkHttp's follow-up limit: `REDIRECT_LIMIT`;
 * 6. anything else: `CONNECTION_FAILED`.
 *
 * Every code is a failure: none of them lets a response reach Dart.
 */
internal fun transportErrorCode(error: Throwable): String {
    val chain = causes(error)
    chain.firstNotNullOfOrNull { it as? TransportException }?.let { return it.code }
    chain.firstNotNullOfOrNull { it as? TrustPinError }?.let { return mapTrustPinError(it) }
    if (chain.any { it is CertificateException || it is SSLPeerUnverifiedException }) {
        return ErrorCode.HANDSHAKE_REJECTED
    }
    if (chain.any { it.message == CONNECTION_GUARD_MESSAGE }) return ErrorCode.HANDSHAKE_REJECTED
    if (chain.any { it is ProtocolException && it.message?.startsWith(OKHTTP_FOLLOW_UP_LIMIT) == true }) {
        return ErrorCode.REDIRECT_LIMIT
    }
    return ErrorCode.CONNECTION_FAILED
}

/**
 * A short message for Dart. It names the failure, never a header, a body or a
 * URL: OkHttp's own messages carry redacted URLs at most (no query), and the
 * transport's own messages carry none.
 */
internal fun transportErrorMessage(error: Throwable): String {
    val chain = causes(error)
    chain.firstNotNullOfOrNull { it as? TransportException }?.let { return it.message ?: it.code }
    chain.firstNotNullOfOrNull { it as? TrustPinError }?.let { return it.message ?: it.javaClass.simpleName }
    return error.message ?: error.javaClass.simpleName
}

/** [error], its causes, and the suppressed exceptions of each, without cycles. */
private fun causes(error: Throwable): List<Throwable> {
    val seen = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<Throwable, Boolean>())
    val out = mutableListOf<Throwable>()
    val queue = ArrayDeque<Throwable>().apply { add(error) }
    while (queue.isNotEmpty() && out.size < 64) {
        val next = queue.removeFirst()
        if (!seen.add(next)) continue
        out += next
        next.cause?.let { queue.add(it) }
        next.suppressed.forEach { queue.add(it) }
    }
    return out
}
