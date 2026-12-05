import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'trustpin_sdk_method_channel.dart';

/// The platform interface for the TrustPin SDK plugin.
///
/// Platform-specific implementations should extend this class and override
/// all methods. The default implementation uses [MethodChannelTrustPinSDK].
abstract class TrustPinSDKPlatform extends PlatformInterface {
  /// Constructs a TrustPinSDKPlatform.
  TrustPinSDKPlatform() : super(token: _token);

  static final Object _token = Object();

  static TrustPinSDKPlatform _instance = MethodChannelTrustPinSDK();

  /// The default instance of [TrustPinSDKPlatform] to use.
  ///
  /// Defaults to [MethodChannelTrustPinSDK].
  static TrustPinSDKPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [TrustPinSDKPlatform] when
  /// they register themselves.
  static set instance(TrustPinSDKPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  /// Initializes the TrustPin SDK with the given credentials.
  ///
  /// When [instanceId] is null, the global default instance is used.
  /// When provided, a named instance is created or retrieved.
  Future<void> setup(
    String organizationId,
    String projectId,
    String publicKey, {
    Uri? configurationURL,
    String mode = 'strict',
    String? instanceId,
    String? embeddedConfigurationFile,
  }) {
    throw UnimplementedError('setup() has not been implemented.');
  }

  /// Initializes the TrustPin SDK by loading credentials from a platform
  /// bundle file at the native layer. The Dart side never reads or parses the
  /// file; iOS/macOS read a Plist via `TrustPinConfiguration.fromPlist`,
  /// Android reads a JSON asset via `TrustPinConfiguration.fromAssets`.
  ///
  /// Per-platform filename arguments are forwarded verbatim to the matching
  /// native loader. A null value tells the native side to use its own default
  /// (`TrustPin-Info.plist` on iOS/macOS, `trustpin.json` on Android).
  Future<void> setupWithNativeBundle({
    String? iosFileName,
    String? androidFileName,
    String? macosFileName,
    String? instanceId,
  }) {
    throw UnimplementedError(
        'setupWithNativeBundle() has not been implemented.');
  }

  /// Sets the logging verbosity level.
  ///
  /// When [instanceId] is null, the global default instance is used.
  Future<void> setLogLevel(String logLevel, {String? instanceId}) {
    throw UnimplementedError('setLogLevel() has not been implemented.');
  }

  /// Waits until the pinning configuration has been fetched, signature-
  /// verified, and accepted by the SDK's integrity check — the explicit
  /// fail-closed gate that complements the now non-blocking [setup].
  ///
  /// When [timeoutMs] is non-null and positive, it bounds the wait; otherwise
  /// the native SDK's default timeout applies. When [instanceId] is null, the
  /// global default instance is used.
  Future<void> awaitConfiguration({int? timeoutMs, String? instanceId}) {
    throw UnimplementedError('awaitConfiguration() has not been implemented.');
  }

  /// Returns `true` when a validated pinning payload is cached and usable
  /// without a new fetch. Pure state read — never triggers a fetch or blocks.
  ///
  /// When [instanceId] is null, the global default instance is used.
  Future<bool> isConfigurationLoaded({String? instanceId}) {
    throw UnimplementedError(
        'isConfigurationLoaded() has not been implemented.');
  }

  /// A broadcast stream of raw event maps produced by the plugin's native
  /// validation hub, which listens to the native SDK's global validation
  /// listener.
  ///
  /// Each event map carries `kind` (`'success'`, `'failure'` or
  /// `'outcome'`), `instanceId` and `domain`. Failure events add `code`
  /// (stable error code), `message`, and `certificatePem` (the presented leaf
  /// certificate); a `null` `code` marks a success event. Outcome events add
  /// `outcome`: `{isAccepted, matchedPin, caCoverage}`.
  ///
  /// The listener is global on the native side: one stream reports events
  /// from every TrustPin instance, distinguished by `instanceId`. The native
  /// hub is installed when the plugin attaches to an engine; events reach
  /// this stream while it has a subscriber.
  Stream<Map<Object?, Object?>> get validationEvents {
    throw UnimplementedError('validationEvents has not been implemented.');
  }

  /// A broadcast stream of raw SDK log-message maps produced by the native
  /// SDK's global log sink.
  ///
  /// Each event map carries `level` (`'error'` / `'info'` / `'debug'`),
  /// `instanceId`, and `message`. The sink is global on the native side: one
  /// stream carries the output of every TrustPin instance. The native sink is
  /// installed when the first Dart subscription starts and removed when the
  /// last one cancels.
  Stream<Map<Object?, Object?>> get logEvents {
    throw UnimplementedError('logEvents has not been implemented.');
  }

  /// Calls the native `validateConnection(host, port[, timeout])`: the native
  /// SDK connects to [host]:[port] and runs platform trust, the host name
  /// check and the pin check on that connection.
  ///
  /// Completes with the outcome in its platform form,
  /// `{isAccepted: bool, matchedPin: String, caCoverage: String}`; a refused
  /// server completes with an error. When [timeoutMs] is non-null it is
  /// sent as is (the native side uses its default for a non-positive value
  /// and clamps the rest to 10–120 s); when null the key is omitted. When
  /// [instanceId] is null, the global default instance is used.
  Future<Map<Object?, Object?>> validateConnection(
    String host, {
    int port = 443,
    int? timeoutMs,
    String? instanceId,
  }) {
    throw UnimplementedError('validateConnection() has not been implemented.');
  }

  /// The headers the native instance's attestation provider supplies for a
  /// request to [url], given the request's [method] and [headers].
  ///
  /// Empty when no provider is registered (the app doesn't use
  /// `trustpin_attest`), the URL isn't HTTPS, or the provider doesn't answer
  /// in time. When [instanceId] is null, the global default instance is used.
  Future<Map<String, String>> attestationHeaders(
    String url, {
    String method = 'GET',
    Map<String, String> headers = const {},
    String? instanceId,
  }) {
    throw UnimplementedError('attestationHeaders() has not been implemented.');
  }

  /// The headers to send when a request is redirected to [url]: [headers]
  /// without any attestation header, plus the provider's headers for [url].
  ///
  /// When [instanceId] is null, the global default instance is used.
  Future<Map<String, String>> redirectedRequestHeaders(
    String url, {
    String method = 'GET',
    Map<String, String> headers = const {},
    String? instanceId,
  }) {
    throw UnimplementedError(
        'redirectedRequestHeaders() has not been implemented.');
  }
}
