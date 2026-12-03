package cloud.trustpin.flutter.sdk

import android.content.Context
import cloud.trustpin.flutter.sdk.transport.TransportPlugin
import cloud.trustpin.kotlin.sdk.TrustPin
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.StandardMethodCodec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel

/**
 * Flutter method-channel entry point. All handler logic lives in
 * `MethodHandlers.kt`; this file owns only the registration and the
 * method-name dispatch.
 *
 * The channel is registered with a background TaskQueue, so call handlers and
 * result callbacks run off the platform thread. The coroutine scope is anchored
 * on [Dispatchers.Default]; no thread-bouncing per call.
 */
class TrustPinSDKPlugin : FlutterPlugin, MethodCallHandler {

    private lateinit var channel: MethodChannel
    private lateinit var validationEventsChannel: EventChannel
    private lateinit var logEventsChannel: EventChannel
    private var validationEvents: PluginValidationHub.StreamHandler? = null
    private var transport: TransportPlugin? = null

    internal val coroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    /**
     * Application Context captured at engine attachment. Required by the
     * native SDK's `withAndroidStorage(context)` hardening chain, which must
     * be applied to every [cloud.trustpin.kotlin.sdk.TrustPinConfiguration]
     * passed to `setup` on Android.
     */
    internal var applicationContext: Context? = null
        private set

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        applicationContext = binding.applicationContext
        val messenger = binding.binaryMessenger
        channel = MethodChannel(
            messenger,
            CHANNEL_NAME,
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()
        )
        channel.setMethodCallHandler(this)

        // The hub's SDK listener stays installed while any engine is
        // attached; this engine's Dart sink joins it while Dart listens.
        val hub = PluginValidationHub.shared
        hub.attach()
        val handler = hub.StreamHandler()
        validationEvents = handler
        validationEventsChannel = EventChannel(messenger, VALIDATION_EVENTS_CHANNEL_NAME)
        validationEventsChannel.setStreamHandler(handler)

        logEventsChannel = EventChannel(messenger, LOG_EVENTS_CHANNEL_NAME)
        logEventsChannel.setStreamHandler(LogEventsStreamHandler())

        // The native HTTP transport: this engine's request table over the
        // process-wide pinned clients.
        transport = TransportPlugin().also { it.register(messenger) }
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            Method.SETUP -> handleSetup(call, result)
            Method.SETUP_FROM_BUNDLE -> handleSetupWithNativeBundle(call, result)
            Method.SET_LOG_LEVEL -> handleSetLogLevel(call, result)
            Method.VALIDATE_CONNECTION -> handleValidateConnection(call, result)
            Method.AWAIT_CONFIGURATION -> handleAwaitConfiguration(call, result)
            Method.IS_CONFIGURATION_LOADED -> handleIsConfigurationLoaded(call, result)
            Method.ATTESTATION_HEADERS -> handleAttestationHeaders(call, result)
            Method.REDIRECTED_REQUEST_HEADERS -> handleRedirectedRequestHeaders(call, result)
            else -> result.notImplemented()
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        validationEventsChannel.setStreamHandler(null)
        logEventsChannel.setStreamHandler(null)
        // This engine's transport requests are cancelled; the pinned clients
        // stay for the other engines and the life of the process.
        transport?.unregister()
        transport = null
        // The engine goes away without a Dart-side cancel: drop its sink
        // and its share of the hub (the hub removes the SDK listener after
        // the last engine), and the global log sink it fed.
        validationEvents?.close()
        validationEvents = null
        PluginValidationHub.shared.detach()
        TrustPin.setLogSink(null)
        coroutineScope.cancel()
        applicationContext = null
    }
}
