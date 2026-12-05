# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [8.0.0]

Requires the TrustPin native SDKs 8.0.x. Every item marked **Breaking** has a
migration note in the README ("Migrating to 8.0.0"). Going back from 8.0.0 to
a 7.x release of this package is not supported.

### Added

- `TrustPinDioAdapter`: a Dio `HttpClientAdapter`
  (`Dio()..httpClientAdapter = TrustPinDioAdapter()`) that sends each request
  through the platform's HTTP client, pinned by TrustPin in the TLS handshake
  of every connection, each redirect hop included.
- `validateConnection` returns a `TrustPinVerificationOutcome`: whether the
  server was accepted, which kind of pin matched (`matchedPin`) and whether
  the domain's certificate authority policy matched (`caCoverage`). Code that
  ignores the value needs no change.
- `TrustPin.verificationOutcomes`: one `TrustPinOutcomeEvent` per
  verification, accepted or refused, with the domain and its outcome.
  `TrustPin.validationEvents` is unchanged.
- Error codes `PLATFORM_TRUST_FAILED` (`isPlatformTrustFailed`),
  `HANDSHAKE_REJECTED` (`isHandshakeRejected`) and `INSECURE_REDIRECT`
  (`isInsecureRedirect`).
- The pinned clients work in background isolates initialized with
  `BackgroundIsolateBinaryMessenger.ensureInitialized`.

### Changed

- **Breaking:** `TrustPinHttpClient` sends each request through the
  platform's HTTP client (OkHttp with `trustPin()` on Android, a `URLSession`
  with TrustPin's delegate on iOS and macOS), pinned in the TLS handshake of
  every connection, each redirect hop included. In 7.x it checked the server
  on a separate connection and sent the request on Dart's own connection,
  which TrustPin did not check. It no longer wraps another client:
  `TrustPinHttpClient(http.Client())` does not compile; use
  `TrustPinHttpClient()` or `TrustPinHttpClient(instance: pin)`.
- **Breaking:** requests of the pinned clients follow the platform's HTTP
  client:
  - the system proxy is used, and a debugging proxy that intercepts TLS is
    refused (`PINS_MISMATCH` or `PLATFORM_TRUST_FAILED`); Dart's `HttpClient`
    ignored the system proxy;
  - redirects are followed by the platform's client with its method rules: a
    301, 302 or 303 can turn the request into a `GET` (a `POST` always is),
    a 307 or 308 keeps the method and the body. A redirect from `https` to
    `http` is refused (`INSECURE_REDIRECT`); a 307 or 308 of a streamed request
    body (over 4 MiB, a `StreamedRequest` or a `MultipartRequest`) fails the
    request;
  - cookies and caching are left to Dart: cookies set by the responses of
    intermediate redirects are not seen;
  - on iOS and macOS the reason phrase is the standard phrase for the status
    code, not the server's;
  - on Android at most 128 requests are in flight per engine; beyond that a
    request fails with `TOO_MANY_REQUESTS`.
- **Breaking:** plain `http` URLs sent with the pinned clients are carried
  without pinning, under App Transport Security or the Android cleartext
  traffic policy.
- **Breaking:** a server that the system does not trust, or whose certificate
  is not valid for the host, is refused in every mode, `permissive` included,
  and is reported as `PLATFORM_TRUST_FAILED` by `validateConnection`, by the
  pinned clients and in the validation events.
- **Breaking:** `validateConnection` takes the host only, in ASCII form, or an
  IP address. A value with a scheme, a path, a port, user information or
  whitespace is refused with `INVALID_ARGUMENTS`; nothing is rewritten.
- `validateConnection` checks the server in one native call: system trust,
  the host name, then the pins. `timeout` bounds the whole call: without one,
  30 seconds apply; a given value is kept between 10 and 120 seconds. A
  timeout throws `FETCH_CERTIFICATE_TIMEOUT`, which also covers
  `awaitConfiguration` and a request that waited for the configuration. On
  Android it connects without the system proxy.
- **Breaking:** a server certificate must list the host among its subject
  alternative names; a host named only as the common name is refused.
- **Breaking:** a configuration published for another project is refused
  (`CONFIG_INTEGRITY_FAILED`), and a configuration that lists a domain twice
  fails verification (`CONFIGURATION_VALIDATION_FAILED`).
- **Breaking:** a configuration served from `configurationURL` must be the
  exact signed file. An embedded configuration must be a copy of one
  published for the project; a downloaded configuration older than it, or of
  the same version with other content, is refused.
- **Breaking:** macOS apps, and iPhone and iPad apps that run on a Mac with
  Apple silicon, must be signed with the application identifier entitlement
  of their own App ID; without it, setup fails there with
  `CONFIG_INTEGRITY_FAILED`. Flutter's macOS template signs ad hoc until a
  development team is selected, which fails.
- Certificate authority policies apply on iOS and iPadOS 17.5 and later,
  macOS 27 and later and Android 10 and later. Elsewhere, only the leaf pins
  of a domain apply.
- Native dependencies: TrustPinKit `.upToNextMinor(from: "8.0.0")`;
  `cloud.trustpin:kotlin-sdk` and `cloud.trustpin:trustpin-okhttp`
  `strictly("[8.0.0, 8.1.0)")`; `com.squareup.okhttp3:okhttp` 4.12.0 or later
  on Android.
- Android: the plugin no longer applies the Kotlin Gradle plugin itself.
  Flutter's Gradle plugin applies it, and an app on Android Gradle plugin 9
  with built-in Kotlin builds the plugin with that.

### Removed

- **Breaking:** `TrustPinDioInterceptor`. Use `TrustPinDioAdapter`.
- **Breaking:** `verify` and `fetchCertificate`, with no replacement. A
  single certificate cannot show that the system trusts the server; check a
  server with `validateConnection`, and send requests through the pinned
  clients.

### Documentation

- README: what the pinned clients pin and their limits. WebSockets and other
  `dart:io` sockets are not pinned. An open connection to a host may carry
  further requests after a configuration change, a connection is checked when
  it opens, and a request already sent is not recalled.
- README: "Migrating to 8.0.0", the error table with the new codes and the
  errors of the pinned clients, macOS signing, and troubleshooting.

## [7.1.1]

### Changed

- Android: the plugin requires the native SDK 7.1.1 or later (it accepts patch
  updates within 7.1.x).

## [7.1.0] - 2026-11-02

### Added

- App attestation support, with the new companion package `trustpin_attest`.
  Once it is set up, `TrustPinHttpClient` and `TrustPinDioInterceptor` add
  the `TrustPin-Attestation` header to HTTPS requests for the attested hosts.
  A header the request already carries is never replaced. Without
  `trustpin_attest`, nothing changes.
- `TrustPin.attestationHeaders(url, {method, headers})` and
  `TrustPin.redirectedRequestHeaders(url, {method, headers})`, for HTTP
  clients other than the built-in integrations. Neither throws.
- `TrustPinDioInterceptor(dio: dio)`: with the `Dio` instance, the interceptor
  follows the redirects of attested requests itself.

### Changed

- **Breaking:** requires Flutter 3.44.0 or later, the first stable release
  with Swift Package Manager on by default.
- **Breaking:** iOS and macOS use Swift Package Manager only. The plugin no
  longer ships a podspec; apps that turned Swift Package Manager off must turn
  it back on (`flutter config --enable-swift-package-manager`).
- Updated iOS/macOS native SDK to 7.1.0 and Android native SDK to 7.1.0.
  Native dependencies now accept patch updates within 7.1.x only (SwiftPM
  `upToNextMinor`, Gradle `strictly("[7.1.0, 7.2.0)")`).

### Security

- An attestation header never follows a redirect unchecked. For requests
  that carry one, `TrustPinHttpClient` (and `TrustPinDioInterceptor` given
  `dio`) follow `GET` and `HEAD` redirects themselves: each hop is pinned and
  gets its own header, and credentials and cookies are dropped when the
  redirect leaves the origin, as `dart:io` does. Other requests that carry the
  header aren't followed: the redirect response reaches the app.

## [6.4.0] - 2026-10-03

### Changed

- Updated iOS/macOS native SDK to 6.4.0 and Android native SDK to 6.4.0.
  Native dependencies now accept patch updates within 6.4.x (SwiftPM
  `upToNextMinor`, CocoaPods `~>`, Gradle `strictly("[6.4.0, 6.5.0)")`).

## [6.3.0] - 2026-08-26

### Added

- `TrustPinConfiguration.embeddedConfigurationFile`: name of a signed
  configuration bundled with the app (an iOS/macOS bundle resource, an Android
  asset), used only when no online source and no previously fetched
  configuration is available, typically the app's very first start during an
  outage. It is verified against `publicKey` during setup. Intended only for
  apps whose bundled resources are protected by RASP; see "Embedded
  configuration" in the README.
- The same file can be declared in the platform configuration files read by
  `setupWithNativeBundle`: `EmbeddedConfigurationFile` in `TrustPin-Info.plist`,
  `embedded_configuration_asset` in `trustpin.json`.

### Changed

- Updated iOS/macOS native SDK to 6.3.0 and Android native SDK to 6.3.0.
- A configuration the SDK has fetched and validated is now retained on the
  device and remains usable after a process restart when every configuration
  source is unreachable.

## [6.2.0] - 2026-07-20

### Changed

- Updated iOS/macOS native SDK to 6.2.0 and Android native SDK to 6.2.0.
  Native dependencies now accept patch updates within 6.2.x instead of an
  exact pin (SwiftPM `upToNextMinor`, CocoaPods `~>`, Gradle
  `strictly("[6.2.0, 6.3.0)")`).

## [6.1.0] - 2026-07-09

### Added

- `TrustPin.validationEvents` — static broadcast stream of
  `TrustPinValidationEvent`, surfacing the native SDKs' new validation
  telemetry hook. Events fire for definitive pin verdicts only
  (`PINS_MISMATCH`, `ALL_PINS_EXPIRED`, `DOMAIN_NOT_REGISTERED` in strict
  mode, plus successes on registered domains) and are observe-only: the
  verdict is decided before the event is emitted. Failure events carry the
  presented leaf certificate as PEM. One stream covers all instances; the
  native listener is installed on first listen and removed on last cancel.
- `TrustPin.logs` — static broadcast stream of `TrustPinLogEvent`,
  surfacing the native SDKs' new global log sink. Routes SDK log output
  (level, instanceId, message) into the host app's logging pipeline; while
  no one listens the SDK keeps logging to its platform default. Per-instance
  verbosity remains controlled by `setLogLevel`. The native sink is
  installed on first listen and removed on last cancel.
- New Android-only error codes surfaced through `TrustPinException`:
  `SETUP_IN_PROGRESS` (`isSetupInProgress`), `LOCK_TIMEOUT`
  (`isLockTimeout`), `SSL_CONTEXT_SETUP_FAILED` (`isSslContextSetupFailed`),
  and `UNSUPPORTED_DEVICE` (`isUnsupportedDevice`). These cases previously
  collapsed into `INVALID_PROJECT_CONFIG`. An operation attempted before
  `setup` still maps to `INVALID_PROJECT_CONFIG` on every platform.

### Changed

- Updated iOS/macOS native SDK to 6.1.0 and Android native SDK to 6.1.2.
  No deployment-target or `minSdk` changes.
- Timeouts for `fetchCertificate` and `validateConnection` are now enforced
  by the native SDKs (`timeout:` overloads on iOS/macOS, the `timeout`
  parameter on Android) instead of a plugin-level race. For
  `validateConnection` the caller's timeout still bounds the composed
  operation: the verify phase receives whatever the fetch phase left of the
  budget. Timeouts keep surfacing as `FETCH_CERTIFICATE_TIMEOUT`.

## [6.0.0] - 2026-06-18

### Added

- `TrustPin.awaitConfiguration({timeout})` — explicit fail-closed gate that
  waits until the pinning configuration has been fetched, signature-verified,
  and accepted by the SDK's integrity check. Pairs with the now non-blocking
  `setup`.
- `TrustPin.isConfigurationLoaded` — synchronous, non-fetching state read
  reporting whether a validated pinning payload is currently cached.
- New error codes surfaced through `TrustPinException`: `ALREADY_INITIALIZED`
  (with `isAlreadyInitialized`) and `CONFIG_INTEGRITY_FAILED` (with
  `isConfigIntegrityFailed`).

### Changed

- Updated iOS/macOS native SDK to 6.0.0 and Android native SDK to 6.0.0.
- **Raised minimum deployment targets** to match TrustPinKit 6.0.0: iOS 15,
  macOS 13, watchOS 8, tvOS 15, visionOS 2. Apps consuming this plugin must
  raise their iOS deployment target to 15.0 (the sample app was updated to
  match). Android `minSdk` is unchanged at 25.
- **`setup` is now non-blocking and one-shot.** It performs local credential
  validation and starts a background preload of the pinning configuration; it
  no longer waits on the network. Fetch and validation errors now surface
  fail-closed from `validateConnection` / `verify`, or eagerly from
  `awaitConfiguration`, rather than from `setup`. Calling `setup` a second
  time on the same instance throws `ALREADY_INITIALIZED` — create a separate
  named instance via `TrustPin.instance(id)` for a different pinning context.
- Certificate verification is fail-closed in **both** strict and permissive
  modes: when no validated configuration is available, verification fails with
  `ERROR_FETCHING_PINNING_INFO` regardless of mode.
- **Internal:** the iOS and macOS native sources are now a single shared
  `darwin/` source set (`sharedDarwinSource`) instead of two near-identical
  copies, with `#if`-guarded platform differences. No effect on consumers —
  both CocoaPods and Swift Package Manager integration paths are unchanged.

## [5.0.0] - 2026-05-22

### Added

- iOS/macOS can initialize the SDK using a PList file
- Android can initialize SDK using a JSON file

### Changed

- Updated iOS/macOS native SDK to 5.0.0
- Updated Android native SDK to 5.0.0

## [4.3.0] - 2026-05-14

### Added

- `TrustPin.validateConnection(host, {port, timeout})` — atomic "is this
  connection allowed?" entry point. The platform composes the certificate
  fetch and pin verification inside a single channel call, so the certificate
  never enters the Dart isolate. The `timeout` argument bounds the entire
  operation, closing the gap where `verify` previously could not be
  time-limited.
- `TrustPinConfiguration.fromAssets` for loading the SDK configuration from a
  bundled `trustpin.json` asset (shares the JSON schema with the Android SDK)

### Changed

- `TrustPinHttpClient` and `TrustPinDioInterceptor` now route HTTPS requests
  through `validateConnection`. No source changes required for callers; every
  HTTPS request now takes one channel hop instead of two. The interceptors
  no longer hold any pinning-related Dart state (no caches, no in-flight
  tracking).
- Updated iOS/macOS native SDK to 4.3.1
- Updated Android native SDK to 4.3.2
- Aligned iOS/macOS Swift Package Manager manifests with the Swift 6.1
  toolchain requirement used by CocoaPods and documented in the README.
- iOS/macOS now reject malformed `configurationURL` values with
  `INVALID_PROJECT_CONFIG`, matching Android behavior.
- **Android minSdk bumped from 21 to 25** to match the requirement of the
  underlying `cloud.trustpin:kotlin-sdk:4.3.2`. Apps consuming this plugin
  must declare `minSdk >= 25` in their `android/app/build.gradle`.

### Deprecated

- `TrustPin.verify(domain, certificate)` and
  `TrustPin.fetchCertificate(host, {port, timeout})` are deprecated in favor
  of `TrustPin.validateConnection`. The deprecated methods still work and
  remain useful for diagnostic flows (for example, computing a SHA-256
  fingerprint from the raw PEM), but will be removed in a future major
  release. The same deprecations apply to the corresponding
  `TrustPinSDKPlatform` methods.

## [4.1.0] - 2026-05-02

### Changed

- Upgrade native SDKs to 4.1.0

## [4.0.0] - 2026-08-03

### Changed

- Improved CI/CD

## [3.3.0] - 2026-02-27

### Changed

- Updated SDKs to v3.3.0

## [3.0.1] - 2026-02-23

### Changed

- Added Swift Package Manager support for iOS and macOS
- Updated documentation

## [3.0.0] - 2026-02-19

### Added

- `fetchCertificate()` for OS-level TLS leaf certificate extraction
- `TrustPinConfiguration` class for SDK initialization
- `configurationURL` parameter for self-hosted configurations
- `TrustPinDioInterceptor` for Dio integration
- `TrustPinHttpClient` for http package integration
- `TrustPin.shared` and `TrustPin.instance('id')` for named instances

### Changed

- Renamed `TrustPinSDK` class to `TrustPin` with instance-based API
- Updated native SDKs

## [2.1.0] - 2026-02-09

### Changed

- Updated native SDKs
- Improved documentation

## [2.0.0] - 2026-01-26

### Added

- SPKI and AWS Certificate Manager support

### Changed

- Updated native SDKs

## [1.3.0] - 2026-01-23

### Changed

- Updated native SDKs

## [1.2.0] - 2025-08-14

### Changed

- Updated native SDKs

## [1.0.0] - 2025-08-05

### Added

- Initial release of TrustPin Flutter SDK
- SSL certificate pinning with SHA-256/SHA-512 public key pins
- Support for strict and permissive pinning modes
- Configurable logging levels
- iOS, Android, and macOS platform support
