import 'src/instance_ids.dart';
import 'trustpin_configuration.dart';
import 'trustpin_exception.dart';
import 'trustpin_log_event.dart';
import 'trustpin_log_level.dart';
import 'trustpin_outcome_event.dart';
import 'trustpin_sdk_platform_interface.dart';
import 'trustpin_validation_event.dart';
import 'trustpin_verification_outcome.dart';

export 'http/trustpin_dio_adapter.dart';
export 'http/trustpin_http_client.dart';
export 'trustpin_configuration.dart';
export 'trustpin_exception.dart';
export 'trustpin_log_event.dart';
export 'trustpin_log_level.dart';
export 'trustpin_mode.dart';
export 'trustpin_outcome_event.dart';
export 'trustpin_validation_event.dart';
export 'trustpin_verification_outcome.dart';

/// TrustPin SSL certificate pinning SDK for Flutter applications.
///
/// Validates server certificates against pinning configuration to mitigate
/// man-in-the-middle (MITM) attacks. Supports strict and permissive modes.
///
/// Use [shared] for a single-project app, or [instance] for libraries and
/// multi-tenant setups.
///
/// ## Basic Usage
///
/// ```dart
/// import 'package:trustpin_sdk/trustpin_sdk.dart';
///
/// // Initialize the shared instance with your project credentials
/// const config = TrustPinConfiguration(
///   organizationId: 'your-org-id',
///   projectId: 'your-project-id',
///   publicKey: 'your-base64-public-key',
///   mode: TrustPinMode.strict, // Use strict mode in production
/// );
/// await TrustPin.shared.setup(config);
///
/// // Check a server: the native SDK connects, runs the platform's trust
/// // evaluation and the host name check, then checks the pins.
/// final outcome = await TrustPin.shared.validateConnection('api.example.com');
/// print('Accepted, matched pin: ${outcome.matchedPin}');
/// ```
///
/// ## Multiple Instances
///
/// Libraries or multi-tenant apps can use named instances to avoid conflicts:
///
/// ```dart
/// final pin = TrustPin.instance('com.mylib.networking');
/// await pin.setup(config);
/// await pin.validateConnection('api.example.com');
/// ```
///
/// ## Pinning Modes
///
/// - [TrustPinMode.strict]: Throws errors for unregistered domains (recommended for production)
/// - [TrustPinMode.permissive]: Allows unregistered domains to bypass pinning (development/testing)
///
/// ## Error Handling
///
/// TrustPin provides detailed error information through [TrustPinException] for proper
/// error handling and security monitoring. All errors include specific error codes
/// that can be checked programmatically:
///
/// ```dart
/// try {
///   await TrustPin.shared.validateConnection('api.example.com');
/// } on TrustPinException catch (e) {
///   if (e.isDomainNotRegistered) {
///     print('Domain not configured for pinning');
///   } else if (e.isPinsMismatch) {
///     print('Certificate doesn\'t match configured pins');
///   } else if (e.isPlatformTrustFailed) {
///     print('The system does not trust the server for this host');
///   }
///   // Handle other error types...
/// }
/// ```
///
/// ## Security Considerations
///
/// - Use [TrustPinMode.strict] in production.
/// - Keep your public key out of source control as plain text.
///
/// - Note: Always call [setup] before [validateConnection].
class TrustPin {
  /// Internal instance registry for named instances.
  static final Map<String, TrustPin> _instances = {};

  /// The shared (default) TrustPin instance.
  ///
  /// Use this for most applications that only need a single pinning configuration.
  ///
  /// ```dart
  /// await TrustPin.shared.setup(config);
  /// await TrustPin.shared.validateConnection('api.example.com');
  /// ```
  static final TrustPin shared = TrustPin._(null);

  /// Returns a named TrustPin instance for the given [id].
  ///
  /// Named instances allow libraries or multi-tenant apps to maintain
  /// independent pinning configurations without conflicts. Calling this
  /// method multiple times with the same [id] returns the same instance.
  ///
  /// ```dart
  /// final pin = TrustPin.instance('com.mylib.networking');
  /// await pin.setup(config);
  /// await pin.validateConnection('api.example.com');
  /// ```
  ///
  /// Throws an [ArgumentError] for `'default'` (use [shared]) and for an
  /// empty or blank [id], in every build mode: the native SDKs refuse both
  /// (`TrustPin.instance("default")` is not the default instance on Android,
  /// iOS or macOS). Other ids the native SDKs refuse (outside
  /// `[a-zA-Z0-9._-]`) fail each native call with `INVALID_PROJECT_CONFIG`.
  static TrustPin instance(String id) {
    final trimmed = id.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(
          id, 'id', 'TrustPin instance id cannot be empty');
    }
    if (trimmed == 'default') {
      throw ArgumentError.value(
          id, 'id', 'use TrustPin.shared to access the default instance');
    }
    return _instances.putIfAbsent(id, () => TrustPin._(id));
  }

  /// A broadcast stream of definitive pin-validation verdicts, for field
  /// telemetry (recording suspected machine-in-the-middle incidents) and for
  /// monitoring a pinning rollout.
  ///
  /// The underlying native listener is **global**: this one stream reports
  /// verdicts from every TrustPin instance, each event tagged with the
  /// [TrustPinValidationEvent.instanceId] that produced it (`'default'` for
  /// [shared]). The listener observes; it never decides — by the time an
  /// event arrives the connection has already been allowed or rejected, and
  /// nothing done with the event can change that verdict.
  ///
  /// Failure events fire only for definitive verdicts (`PINS_MISMATCH`,
  /// `ALL_PINS_EXPIRED`, `DOMAIN_NOT_REGISTERED` in strict mode,
  /// `PLATFORM_TRUST_FAILED` in every mode) and carry
  /// the presented leaf certificate as PEM — attacker-supplied data, so
  /// sanitize it before rendering or forwarding. Transient conditions
  /// (configuration fetch failures, timeouts) still fail verification through
  /// the documented error contract but produce no event. Success events fire
  /// when a registered domain's certificate matches a pin.
  ///
  /// ```dart
  /// final subscription = TrustPin.validationEvents.listen((event) {
  ///   if (event.isFailure) {
  ///     analytics.recordPinningIncident(
  ///       domain: event.domain,
  ///       code: event.error!.code,
  ///     );
  ///   }
  /// });
  /// ```
  ///
  /// The native listener is installed when the plugin attaches to its first
  /// engine; events reach Dart while this stream has a subscriber.
  /// Verification outcomes, which travel on the same native channel, are not
  /// on this stream: see [verificationOutcomes].
  static Stream<TrustPinValidationEvent> get validationEvents =>
      TrustPinSDKPlatform.instance.validationEvents
          .where((event) => event[_eventKind] != _outcomeKind)
          .map(TrustPinValidationEvent.fromMap);

  /// A broadcast stream of how each verification was decided: whether the
  /// server was accepted, which kind of pin matched and whether the domain's
  /// certificate authority policy matched.
  ///
  /// One event per verification, accepted or rejected, including rejections
  /// that produce no [validationEvents] failure (configuration fetch
  /// failures, timeouts) and verdicts reused from the native cache. Like
  /// [validationEvents], the stream is global across TrustPin instances and
  /// observational: the connection has already been allowed or rejected.
  /// [validationEvents] keeps its meaning; this is a separate subscription.
  ///
  /// ```dart
  /// final subscription = TrustPin.verificationOutcomes.listen((event) {
  ///   if (event.outcome.caCoverage == TrustPinCACoverage.notMatched) {
  ///     analytics.recordCaPolicyMiss(domain: event.domain);
  ///   }
  /// });
  /// ```
  ///
  /// An outcome the plugin cannot read arrives as a [FormatException] error
  /// event rather than a guessed value.
  static Stream<TrustPinOutcomeEvent> get verificationOutcomes =>
      TrustPinSDKPlatform.instance.validationEvents
          .where((event) => event[_eventKind] == _outcomeKind)
          .map(TrustPinOutcomeEvent.fromMap);

  static const String _eventKind = 'kind';
  static const String _outcomeKind = 'outcome';

  /// A broadcast stream of the native SDK's log output, for routing SDK logs
  /// into the host app's logging pipeline (an in-app console, a file logger,
  /// a crash reporter's breadcrumbs, …).
  ///
  /// The underlying native log sink is **global**: this one stream carries
  /// the output of every TrustPin instance, each message tagged with the
  /// [TrustPinLogEvent.instanceId] that produced it (`'default'` for
  /// [shared]). What is logged — and at which verbosity — is still controlled
  /// per instance via [setLogLevel]; the stream only chooses where
  /// already-filtered messages go. While no one listens, the native SDK logs
  /// to its platform default (logcat on Android, stdout/os_log on iOS/macOS).
  ///
  /// ```dart
  /// final subscription = TrustPin.logs.listen((event) {
  ///   debugPrint('[TrustPin/${event.level.value}] ${event.message}');
  /// });
  /// ```
  ///
  /// The native sink is installed when the first subscription starts and
  /// removed when the last one cancels.
  static Stream<TrustPinLogEvent> get logs =>
      TrustPinSDKPlatform.instance.logEvents.map(TrustPinLogEvent.fromMap);

  /// The instance identifier passed to the native platform layer.
  /// `null` for the shared (default) instance.
  final String? _instanceId;

  /// Private named constructor.
  TrustPin._(this._instanceId) {
    registerInstanceId(this, _instanceId);
  }

  /// Initializes this instance with the given [configuration]. Must be
  /// called before [validateConnection].
  ///
  /// ```dart
  /// const config = TrustPinConfiguration(
  ///   organizationId: 'your-org-id',
  ///   projectId: 'your-project-id',
  ///   publicKey: 'your-base64-public-key',
  ///   mode: TrustPinMode.strict,
  /// );
  /// await TrustPin.shared.setup(config);
  /// ```
  ///
  /// `setup` performs **local validation only**: it checks the credential
  /// shapes, stores them, and starts a *background* preload of the pinning
  /// configuration. It does not wait for the network, so it no longer throws
  /// fetch or validation errors. Those surface later — fail-closed — from
  /// [validateConnection], or eagerly from [awaitConfiguration].
  ///
  /// Setup is **one-shot**: once an instance is configured, a second call
  /// throws `ALREADY_INITIALIZED`. To use different credentials, create a new
  /// named instance via [instance].
  ///
  /// - Throws [TrustPinException] with code `INVALID_PROJECT_CONFIG` if credentials are invalid or empty.
  /// - Throws [TrustPinException] with code `ALREADY_INITIALIZED` if this instance has already completed setup.
  Future<void> setup(TrustPinConfiguration configuration) async {
    try {
      await TrustPinSDKPlatform.instance.setup(
        configuration.organizationId,
        configuration.projectId,
        configuration.publicKey,
        configurationURL: configuration.configurationURL,
        mode: configuration.mode.value,
        instanceId: _instanceId,
        embeddedConfigurationFile: configuration.embeddedConfigurationFile,
      );
    } catch (e) {
      throw TrustPinException.fromPlatformException(e);
    }
  }

  /// Initializes this instance by loading credentials from a platform bundle
  /// file at the native layer. Must be called before [validateConnection].
  ///
  /// The Dart side never reads, parses, or validates the file. Each native
  /// platform owns the loader and its schema:
  ///
  /// - **iOS / macOS** — `TrustPinConfiguration.fromPlist(.main, fileName:)`
  ///   reads a Plist from the host app's main bundle. Default filename
  ///   `TrustPin-Info.plist`. Keys: `OrganizationId`, `ProjectId`,
  ///   `PublicKey`, optional `Mode` (`"strict"` / `"permissive"`), optional
  ///   `ConfigurationURL` (must be HTTPS), optional
  ///   `EmbeddedConfigurationFile` (bundled resource name; see
  ///   [TrustPinConfiguration.embeddedConfigurationFile]).
  /// - **Android** — `TrustPinConfiguration.fromAssets(context, fileName)`
  ///   reads a JSON asset from `android/app/src/main/assets/`. Default
  ///   filename `trustpin.json`. Keys: `organization_id`, `project_id`,
  ///   `public_key`, optional `mode`, optional `configuration_url`, optional
  ///   `embedded_configuration_asset` (bundled asset name; see
  ///   [TrustPinConfiguration.embeddedConfigurationFile]). The native loader
  ///   chains `withAndroidStorage(context)` internally.
  ///
  /// Override the per-platform filename to support multi-environment setups
  /// (staging / production). Pass `null` (the default) to use the SDK
  /// default for that platform.
  ///
  /// ```dart
  /// // Default filenames on each platform.
  /// await TrustPin.shared.setupWithNativeBundle();
  ///
  /// // Custom filenames per platform.
  /// await TrustPin.shared.setupWithNativeBundle(
  ///   iosFileName: 'TrustPin-Staging.plist',
  ///   macosFileName: 'TrustPin-Staging.plist',
  ///   androidFileName: 'trustpin-staging.json',
  /// );
  /// ```
  ///
  /// - Throws [TrustPinException] with code `INVALID_PROJECT_CONFIG` if the
  ///   bundle file is missing, malformed, or fails schema validation on the
  ///   native side.
  /// - Throws [TrustPinException] with code `ERROR_FETCHING_PINNING_INFO` if
  ///   the pinning configuration cannot be retrieved after loading the file.
  /// - Throws [TrustPinException] with code `CONFIGURATION_VALIDATION_FAILED`
  ///   if the configuration is rejected.
  Future<void> setupWithNativeBundle({
    String? iosFileName,
    String? androidFileName,
    String? macosFileName,
  }) async {
    try {
      await TrustPinSDKPlatform.instance.setupWithNativeBundle(
        iosFileName: iosFileName,
        androidFileName: androidFileName,
        macosFileName: macosFileName,
        instanceId: _instanceId,
      );
    } catch (e) {
      throw TrustPinException.fromPlatformException(e);
    }
  }

  /// Waits until this instance's pinning configuration has been fetched,
  /// signature-verified, and accepted by the SDK's integrity check — the
  /// explicit fail-closed gate that complements the now non-blocking [setup].
  ///
  /// [setup] validates credentials locally and refreshes the configuration in
  /// the *background*; it deliberately does not block on the network. Call
  /// this when your integration must not proceed without a validated
  /// configuration (for example, gating app start). Returns immediately when
  /// a configuration is already available.
  ///
  /// ```dart
  /// await TrustPin.shared.setup(config); // local validation only
  /// try {
  ///   await TrustPin.shared.awaitConfiguration(
  ///     timeout: const Duration(seconds: 10),
  ///   );
  /// } on TrustPinException catch (e) {
  ///   // Hard stop — do not build an unpinned HTTP client.
  /// }
  /// ```
  ///
  /// [timeout] bounds the wait; when `null`, the native SDK's default applies.
  /// The native side clamps it to its supported range (currently 10–120s).
  /// For a synchronous, non-fetching state read use [isConfigurationLoaded].
  ///
  /// - Throws [TrustPinException] with code `INVALID_PROJECT_CONFIG` if [setup] has not been called.
  /// - Throws [TrustPinException] with code `ERROR_FETCHING_PINNING_INFO` if the configuration cannot be retrieved.
  /// - Throws [TrustPinException] with code `CONFIGURATION_VALIDATION_FAILED` if the payload signature does not validate.
  /// - Throws [TrustPinException] with code `CONFIG_INTEGRITY_FAILED` if the configuration fails the SDK's integrity check.
  /// - Throws [TrustPinException] with code `FETCH_CERTIFICATE_TIMEOUT` if [timeout] is exceeded.
  Future<void> awaitConfiguration({Duration? timeout}) async {
    try {
      await TrustPinSDKPlatform.instance.awaitConfiguration(
        timeoutMs: timeout?.inMilliseconds,
        instanceId: _instanceId,
      );
    } catch (e) {
      throw TrustPinException.fromPlatformException(e);
    }
  }

  /// Whether a validated pinning payload is currently cached and usable by
  /// [validateConnection] without a new fetch.
  ///
  /// Pure state read — never triggers a fetch and never blocks. Use
  /// [awaitConfiguration] to actively wait for a configuration. A `true`
  /// result reflects the moment of the read; a previously loaded
  /// configuration can expire if it cannot be refreshed for an extended
  /// period.
  ///
  /// ```dart
  /// if (await TrustPin.shared.isConfigurationLoaded) {
  ///   // Safe to make pinned requests without an initial network wait.
  /// }
  /// ```
  Future<bool> get isConfigurationLoaded async {
    try {
      return await TrustPinSDKPlatform.instance
          .isConfigurationLoaded(instanceId: _instanceId);
    } catch (e) {
      throw TrustPinException.fromPlatformException(e);
    }
  }

  /// Sets the log level for this instance.
  ///
  /// Use [TrustPinLogLevel.error] or [TrustPinLogLevel.none] in production.
  /// Set the level before [setup] for complete coverage.
  Future<void> setLogLevel(TrustPinLogLevel level) async {
    try {
      await TrustPinSDKPlatform.instance
          .setLogLevel(level.value, instanceId: _instanceId);
    } catch (e) {
      throw TrustPinException.fromPlatformException(e);
    }
  }

  /// Connects to [host]:[port] and checks the server with this instance's
  /// pinning configuration. Returns how the server was accepted.
  ///
  /// The check runs in the native SDK, on the connection it makes: the
  /// platform's trust evaluation, the host name check, then the pins of the
  /// domain. The certificate never enters the Dart isolate.
  ///
  /// ```dart
  /// try {
  ///   final outcome = await TrustPin.shared.validateConnection('api.example.com');
  ///   print('Matched pin: ${outcome.matchedPin.name}');
  /// } on TrustPinException catch (e) {
  ///   if (e.isPinsMismatch) {
  ///     // Certificate didn't match any configured pin.
  ///   }
  /// }
  /// ```
  ///
  /// [host] is the host only, in ASCII form: `api.example.com`, an IPv4
  /// address or an IPv6 literal without brackets (`::1`). A value with a
  /// scheme, a path, a port, user information or whitespace, an empty value
  /// and a non-ASCII value are refused with `INVALID_ARGUMENTS` before any
  /// connection is made. Pass an internationalized name in its `xn--` form.
  /// Nothing is rewritten.
  ///
  /// [timeout] bounds the whole operation. When `null` the native default of
  /// 30 seconds applies; the native side keeps a given value between 10 and
  /// 120 seconds.
  ///
  /// The result checks only the connection this call made, not later
  /// connections an HTTP client opens to the same host.
  ///
  /// - Throws [TrustPinException] with code `INVALID_ARGUMENTS` if [host] is not a bare ASCII host.
  /// - Throws [TrustPinException] with code `INVALID_PROJECT_CONFIG` if [setup] has not been called.
  /// - Throws [TrustPinException] with code `PLATFORM_TRUST_FAILED` if the system does not trust the server's chain, or the certificate is not valid for [host].
  /// - Throws [TrustPinException] with code `INVALID_SERVER_CERT` if [host] or [port] is not usable, or the connection failed before the server presented a certificate.
  /// - Throws [TrustPinException] with code `DOMAIN_NOT_REGISTERED` if domain is not configured (strict mode only).
  /// - Throws [TrustPinException] with code `PINS_MISMATCH` if the certificate is rejected.
  /// - Throws [TrustPinException] with code `ALL_PINS_EXPIRED` if no usable pins remain for the domain.
  /// - Throws [TrustPinException] with code `CONFIGURATION_VALIDATION_FAILED` if the configuration lists the domain more than once.
  /// - Throws [TrustPinException] with code `ERROR_FETCHING_PINNING_INFO` if pinning information cannot be retrieved.
  /// - Throws [TrustPinException] with code `FETCH_CERTIFICATE_TIMEOUT` if [timeout] is exceeded.
  /// - Throws [TrustPinException] with code `VALIDATE_CONNECTION_ERROR` if the platform's reply cannot be read as an accepted outcome.
  Future<TrustPinVerificationOutcome> validateConnection(
    String host, {
    int port = 443,
    Duration? timeout,
  }) async {
    _checkHost(host);
    final Map<Object?, Object?> reply;
    try {
      reply = await TrustPinSDKPlatform.instance.validateConnection(
        host,
        port: port,
        timeoutMs: timeout?.inMilliseconds,
        instanceId: _instanceId,
      );
    } catch (e) {
      throw TrustPinException.fromPlatformException(e);
    }
    final TrustPinVerificationOutcome outcome;
    try {
      outcome = TrustPinVerificationOutcome.fromMap(reply);
    } on FormatException catch (e) {
      throw TrustPinException(_validateConnectionError,
          'Unreadable validateConnection reply: ${e.message}');
    }
    // The native call returns only for an accepted server; anything else is
    // a broken reply and is refused.
    if (!outcome.isAccepted) {
      throw const TrustPinException(_validateConnectionError,
          'validateConnection replied without accepting the server');
    }
    return outcome;
  }

  static const String _validateConnectionError = 'VALIDATE_CONNECTION_ERROR';

  /// Refuses anything but a bare ASCII host before a connection is made: a
  /// URL, a path, a port, user information, whitespace, an empty or a
  /// non-ASCII value. A colon is allowed only in an IPv6 literal without
  /// brackets. Nothing is rewritten: the native SDK refuses rather than
  /// normalizes, and so does this check.
  static void _checkHost(String host) {
    final ascii = host.codeUnits.every((c) => c > 0x20 && c < 0x7f);
    final refused = host.isEmpty ||
        !ascii ||
        host.contains('/') ||
        host.contains('@') ||
        (host.contains(':') && !_isIPv6Literal(host));
    if (refused) {
      throw TrustPinException(
        'INVALID_ARGUMENTS',
        'Invalid host "$host": pass the host only, in ASCII form '
            '(for example api.example.com), without a scheme, path, port or '
            'user information. Write an internationalized name in its xn-- form.',
      );
    }
  }

  static bool _isIPv6Literal(String host) {
    try {
      Uri.parseIPv6Address(host);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// The header TrustPin app attestation adds to requests. Redirect handling
  /// removes it before a request moves to another URL.
  static const String _attestationHeaderName = 'TrustPin-Attestation';

  /// The attestation headers to add to a request for [url], for HTTP clients
  /// other than [TrustPinHttpClient] and [TrustPinDioAdapter], which add
  /// them automatically. TrustPin does not pin those other clients: only
  /// [TrustPinHttpClient] and [TrustPinDioAdapter] are pinned.
  ///
  /// The headers come from the app attestation provider registered on this
  /// instance by the `trustpin_attest` package. Without it, for a non-HTTPS
  /// [url], or when no token is ready in time, the result is empty and the
  /// request should go out without them. [headers] are the request's own
  /// headers; a token bound to a header (for example `Authorization`) is
  /// bound to its value here.
  ///
  /// ```dart
  /// final extra = await TrustPin.shared.attestationHeaders(
  ///   uri,
  ///   headers: {'Authorization': 'Bearer $token'},
  /// );
  /// ```
  ///
  /// Never throws. If your client follows redirects, use
  /// [redirectedRequestHeaders] for every hop.
  Future<Map<String, String>> attestationHeaders(
    Uri url, {
    String method = 'GET',
    Map<String, String> headers = const {},
  }) async {
    try {
      return await TrustPinSDKPlatform.instance.attestationHeaders(
        url.toString(),
        method: method,
        headers: headers,
        instanceId: _instanceId,
      );
    } catch (_) {
      return const {};
    }
  }

  /// The headers to send when a request is redirected to [url]: [headers]
  /// without any attestation header, plus the attestation headers for [url].
  ///
  /// Call it for every redirect your client follows itself, so a header
  /// meant for one host never reaches another. Never throws: if the platform
  /// call fails, the result is [headers] without the attestation header.
  Future<Map<String, String>> redirectedRequestHeaders(
    Uri url, {
    String method = 'GET',
    Map<String, String> headers = const {},
  }) async {
    try {
      return await TrustPinSDKPlatform.instance.redirectedRequestHeaders(
        url.toString(),
        method: method,
        headers: headers,
        instanceId: _instanceId,
      );
    } catch (_) {
      return {
        for (final entry in headers.entries)
          if (entry.key.toLowerCase() != _attestationHeaderName.toLowerCase())
            entry.key: entry.value,
      };
    }
  }
}
