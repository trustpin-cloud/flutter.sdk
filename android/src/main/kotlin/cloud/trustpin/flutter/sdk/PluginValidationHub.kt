package cloud.trustpin.flutter.sdk

import android.os.Handler
import android.os.Looper
import cloud.trustpin.kotlin.sdk.TrustPin
import cloud.trustpin.kotlin.sdk.TrustPinError
import cloud.trustpin.kotlin.sdk.TrustPinValidationListener
import cloud.trustpin.kotlin.sdk.TrustPinVerificationOutcome
import io.flutter.plugin.common.EventChannel
import java.security.cert.X509Certificate
import java.util.concurrent.CopyOnWriteArrayList

/** Receives every event of the [PluginValidationHub], on the SDK's calling thread. */
internal fun interface ValidationEventConsumer {
    fun onEvent(event: Map<String, Any?>)
}

/**
 * The plugin's one listener on the native SDK's global validation listener.
 *
 * Installed when the plugin attaches to its first engine and removed when it
 * detaches from its last one (several engines share it: add-to-app,
 * `FlutterEngineGroup`). Every verdict and every outcome is turned into one
 * event map and handed to each consumer:
 *
 * - `kind: "success"`: `instanceId`, `domain`, `code` = null.
 * - `kind: "failure"`: `instanceId`, `domain`, `code`, `message`, `certificatePem`.
 * - `kind: "outcome"`: `instanceId`, `domain`, `outcome` =
 *   `{isAccepted, matchedPin, caCoverage}` (see [toWire]).
 *
 * Consumers are each engine's Dart event sink, while Dart listens, and any
 * correlator the plugin registers for itself, always. A consumer that throws
 * is skipped; the others still receive the event. The callbacks come from SDK
 * internals, including TLS handshake threads, so consumers must not block.
 *
 * [install] sets the SDK listener; tests pass a recorder.
 */
internal class PluginValidationHub(
    private val install: (TrustPinValidationListener?) -> Unit,
) : TrustPinValidationListener {

    private val lock = Any()
    private var engines = 0
    private val consumers = CopyOnWriteArrayList<ValidationEventConsumer>()

    fun attach() {
        synchronized(lock) {
            engines += 1
            if (engines == 1) install(this)
        }
    }

    fun detach() {
        synchronized(lock) {
            if (engines == 0) return
            engines -= 1
            if (engines == 0) install(null)
        }
    }

    fun addConsumer(consumer: ValidationEventConsumer) {
        consumers.add(consumer)
    }

    fun removeConsumer(consumer: ValidationEventConsumer) {
        consumers.remove(consumer)
    }

    override fun onValidationFailure(
        instanceId: String,
        domain: String,
        error: TrustPinError,
        presentedCertificate: X509Certificate,
    ) {
        deliver(
            mapOf(
                EventKey.KIND to EventKind.FAILURE,
                EventKey.INSTANCE_ID to instanceId,
                EventKey.DOMAIN to domain,
                EventKey.CODE to mapTrustPinError(error),
                EventKey.MESSAGE to error.message,
                EventKey.CERTIFICATE_PEM to encodePemCertificate(presentedCertificate),
            )
        )
    }

    override fun onValidationSuccess(instanceId: String, domain: String) {
        deliver(
            mapOf(
                EventKey.KIND to EventKind.SUCCESS,
                EventKey.INSTANCE_ID to instanceId,
                EventKey.DOMAIN to domain,
                // A null code marks a success event on the Dart side.
                EventKey.CODE to null,
            )
        )
    }

    override fun onValidationOutcome(
        instanceId: String,
        domain: String,
        outcome: TrustPinVerificationOutcome,
    ) {
        deliver(
            mapOf(
                EventKey.KIND to EventKind.OUTCOME,
                EventKey.INSTANCE_ID to instanceId,
                EventKey.DOMAIN to domain,
                EventKey.OUTCOME to outcome.toWire(),
            )
        )
    }

    private fun deliver(event: Map<String, Any?>) {
        for (consumer in consumers) {
            try {
                consumer.onEvent(event)
            } catch (_: RuntimeException) {
                // Observational only: one broken consumer must not keep the
                // event from the others, nor reach the SDK's handshake thread.
            }
        }
    }

    /**
     * One engine's validation event channel: its Dart sink becomes a
     * consumer while Dart listens. [close] removes it when the engine goes
     * away without a Dart-side cancel.
     */
    inner class StreamHandler : EventChannel.StreamHandler {

        // Lazy: `Looper.getMainLooper()` is unavailable in JVM unit tests.
        private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
        @Volatile private var consumer: ValidationEventConsumer? = null

        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            close()
            // The event sink must be called on the platform main thread.
            val sink = ValidationEventConsumer { event -> mainHandler.post { events.success(event) } }
            consumer = sink
            addConsumer(sink)
        }

        override fun onCancel(arguments: Any?) {
            close()
        }

        fun close() {
            consumer?.let { removeConsumer(it) }
            consumer = null
        }
    }

    companion object {
        /** The process-wide hub over [TrustPin.setValidationListener]. */
        val shared = PluginValidationHub { TrustPin.setValidationListener(it) }
    }
}
