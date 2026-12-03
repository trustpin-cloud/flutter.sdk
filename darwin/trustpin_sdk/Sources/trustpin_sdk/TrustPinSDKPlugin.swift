#if canImport(Flutter)
@preconcurrency import Flutter
#elseif canImport(FlutterMacOS)
@preconcurrency import FlutterMacOS
#endif

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Flutter method-channel entry point. All handler logic lives in
/// `MethodHandlers.swift`; this file owns only the registration and the
/// method-name dispatch.
public final class TrustPinSDKPlugin: NSObject, FlutterPlugin {

    /// This engine's validation event channel handler; closed on detach.
    private let validationEvents: PluginValidationHub.StreamHandler

    /// This engine's native HTTP transport channel; its requests are
    /// cancelled on detach.
    private let transport: TransportPlugin

    private init(validationEvents: PluginValidationHub.StreamHandler, transport: TransportPlugin) {
        self.validationEvents = validationEvents
        self.transport = transport
        super.init()
    }

    private static let channelName = "cloud.trustpin.sdk.flutter"
    private static let validationEventsChannelName =
        "cloud.trustpin.sdk.flutter/validation_events"
    private static let logEventsChannelName =
        "cloud.trustpin.sdk.flutter/log_events"

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel: FlutterMethodChannel
        #if os(iOS)
        // iOS registers the channel on a background task queue, so handlers
        // and result callbacks run off the platform thread.
        let taskQueue = registrar.messenger().makeBackgroundTaskQueue?()
        channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger(),
            codec: FlutterStandardMethodCodec.sharedInstance(),
            taskQueue: taskQueue
        )
        #else
        // macOS FlutterEngine does not yet implement `makeBackgroundTaskQueue`
        // (the protocol method is @optional with a TODO in the framework, and
        // calling it through the relay crashes with an unrecognized selector).
        // Result delivery therefore must go through the main thread — handled
        // inside `ResultBox.deliver(_:)`.
        channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger
        )
        #endif
        // The hub's SDK listener stays installed while any engine is
        // registered; this engine's Dart sink joins it while Dart listens.
        let hub = PluginValidationHub.shared
        hub.attach()
        let validationEvents = hub.makeStreamHandler()
        // The transport's handshake-reason correlation (plan 1.2) is a
        // consumer of the hub for as long as the process runs.
        hub.add(HandshakeVerdicts.shared)
        let transport = TransportPlugin.register(with: registrar)
        let plugin = TrustPinSDKPlugin(validationEvents: validationEvents, transport: transport)
        registrar.addMethodCallDelegate(plugin, channel: channel)
        #if os(iOS)
        // Published so that iOS calls `detachFromEngine(for:)`. macOS has no
        // detach callback: there the hub stays attached for the process.
        registrar.publish(plugin)
        #endif

        // Validation telemetry and SDK log routing. Both event channels stay
        // on the main thread; the handlers hop every event to the main queue
        // before touching the sink.
        #if os(iOS)
        let messenger = registrar.messenger()
        #else
        let messenger = registrar.messenger
        #endif
        let validationEventsChannel = FlutterEventChannel(
            name: validationEventsChannelName,
            binaryMessenger: messenger
        )
        validationEventsChannel.setStreamHandler(validationEvents)

        let logEventsChannel = FlutterEventChannel(
            name: logEventsChannelName,
            binaryMessenger: messenger
        )
        logEventsChannel.setStreamHandler(LogEventsStreamHandler())
    }

    #if os(iOS)
    /// The engine goes away without a Dart-side cancel: drop its sink and
    /// its share of the hub (the hub removes the SDK listener after the last
    /// engine).
    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        validationEvents.close()
        transport.detach()
        PluginValidationHub.shared.detach()
    }
    #endif

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let box = ResultBox(result)
        switch call.method {
        case Method.setup:                  handleSetup(call, box: box)
        case Method.setupWithNativeBundle:  handleSetupWithNativeBundle(call, box: box)
        case Method.setLogLevel:            handleSetLogLevel(call, box: box)
        case Method.validateConnection:     handleValidateConnection(call, box: box)
        case Method.awaitConfiguration:     handleAwaitConfiguration(call, box: box)
        case Method.isConfigurationLoaded:  handleIsConfigurationLoaded(call, box: box)
        case Method.attestationHeaders:     handleAttestationHeaders(call, box: box)
        case Method.redirectedRequestHeaders:
            handleRedirectedRequestHeaders(call, box: box)
        default:                            box.deliver(FlutterMethodNotImplemented)
        }
    }
}
