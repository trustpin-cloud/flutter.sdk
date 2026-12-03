# TrustPin SDK for Flutter

[![pub package](https://img.shields.io/pub/v/trustpin_sdk.svg)](https://pub.dev/packages/trustpin_sdk)
[![documentation](https://img.shields.io/badge/documentation-GitHub%20Pages-blue)](https://trustpin-cloud.github.io/flutter.sdk/)
[![platform](https://img.shields.io/badge/platform-flutter-blue)](https://flutter.dev)
[![platform](https://img.shields.io/badge/platform-dart-blue)](https://dart.dev)

A comprehensive Flutter plugin for **[TrustPin](https://trustpin.cloud)** SSL certificate pinning that provides robust security against man-in-the-middle (MITM) attacks by validating server certificates against pre-configured public key pins.

> Get started at [TrustPin.cloud](https://trustpin.cloud) | Manage your certificates in the [Cloud Console](https://app.trustpin.cloud)

## Table of Contents

- [Features](#features)
- [Installation](#installation)
- [Platform Setup](#platform-setup)
- [Quick Start](#quick-start)
- [Advanced Usage](#advanced-usage)
- [API Reference](#api-reference)
- [Error Handling](#error-handling)
- [Example App](#example-app)

## Features

- **SSL Certificate Pinning**: Advanced certificate validation using SHA-256/SHA-512 public key pins
- **Signed Configuration**: Cryptographically signed pinning configurations
- **Cross-platform Support**: Native implementations for iOS (Swift), Android (Kotlin), and macOS (Swift)
- **Flexible Pinning Modes**: Support for strict (production) and permissive (development) validation modes
- **Connection Validation**: `validateConnection` connects to a host and runs the platform's trust evaluation, the host name check and the pin check in one native call, and returns how the server was accepted
- **HTTP Client Integration**: Interceptors for Dio and the http package that check the server with `validateConnection` before each HTTPS request. They do not pin the request's own connection (see [Integration with Dio](#integration-with-dio))
- **App Attestation**: With the companion [`trustpin_attest`](trustpin_attest/README.md) package, the same interceptors add a `TrustPin-Attestation` token proving the request comes from your genuine app on a genuine device
- **Multiple Instances**: Use `TrustPin.shared` for single-project apps, or `TrustPin.instance('id')` for libraries and multi-tenant setups
- **Comprehensive Error Handling**: Detailed error types with programmatic checking capabilities
- **Configurable Logging**: Multiple log levels for debugging, monitoring, and production use
- **Thread Safety**: Built with Flutter's async/await pattern and native concurrency models

## Installation

Add TrustPin SDK to your `pubspec.yaml`:

```yaml
dependencies:
  trustpin_sdk: ^8.0.0
```

Then install the package:

```bash
flutter pub get
```

> **Flutter 3.44.0 or later; iOS and macOS through Swift Package Manager
> only.** From 7.1.0 the plugin ships no podspec. Flutter 3.44 is the first
> stable release with Swift Package Manager on by default; if you turned it
> off, turn it back on:
> ```bash
> flutter config --enable-swift-package-manager
> ```

## Platform Setup

### iOS Requirements

- **Minimum iOS Version**: 15.0+
- **Xcode**: 16.3+
- **Swift**: 6.1+
- **Native Dependencies**: TrustPinKit 8.0.x, through Swift Package Manager (CocoaPods isn't supported from 7.1.0)

### macOS Requirements

- **Minimum macOS Version**: 13.0+
- **Xcode**: 16.3+
- **Swift**: 6.1+
- **Native Dependencies**: TrustPinKit 8.0.x, through Swift Package Manager (CocoaPods isn't supported from 7.1.0)

> Set `MACOSX_DEPLOYMENT_TARGET = 13.0` (or higher; `IPHONEOS_DEPLOYMENT_TARGET
> = 15.0` on iOS) in your Xcode project's build settings. Flutter uses this
> value to align the generated Swift Package Manager wrapper with TrustPin's
> minimum platform, but only when it builds: `flutter pub get` resets the
> wrapper to Flutter's default. Before building from Xcode, run
> `flutter build macos --config-only` (or `flutter build ios --config-only`),
> or Xcode reports "The package product 'trustpin-sdk-product' requires minimum
> platform version 13.0".

For sandboxed macOS apps, add the network client entitlement:

```xml
<!-- In DebugProfile.entitlements and Release.entitlements -->
<key>com.apple.security.network.client</key>
<true/>
```

### Android Requirements

- **Minimum SDK**: API 25 (Android 7.1)+
- **Compile SDK**: API 36
- **Kotlin**: 2.3.0+
- **Native Dependencies**: TrustPin Kotlin SDK 8.0.x and its OkHttp integration, with OkHttp 4.12.0 or later (automatically configured via Gradle)

> The Flutter plugin declares `minSdk = 25` because the underlying TrustPin
> Kotlin SDK requires it. Apps consuming the plugin must therefore
> declare `minSdk >= 25` in their `android/app/build.gradle`.

### Network Permissions

The SDK requires network access to fetch pinning configurations from `https://cdn.trustpin.cloud`.

#### Android
Flutter adds the network permission only to debug and profile builds. Declare it in your app's
`android/app/src/main/AndroidManifest.xml` so release builds can reach the network:
```xml
<uses-permission android:name="android.permission.INTERNET" />
```

#### iOS / macOS
Network access is enabled by default. No additional configuration required.

## Quick Start

### 1. Get Your Credentials

Sign up at [TrustPin Cloud Console](https://app.trustpin.cloud) and create a project to get your:
- Organization ID
- Project ID
- Public Key (Base64-encoded)

### 2. Initialize the SDK

The **recommended** way to initialize TrustPin is to ship a platform-native
configuration file with your app and let the native TrustPin SDK load it.
The Dart side never reads, parses, or validates the file — each native
platform owns its loader — which keeps credentials out of your Dart code
and aligns the Flutter SDK with the iOS, macOS, and Android SDKs.

```dart
import 'package:trustpin_sdk/trustpin_sdk.dart';

Future<void> initializeTrustPin() async {
  // Optional: enable debug logging during development
  await TrustPin.shared.setLogLevel(TrustPinLogLevel.debug);

  // Load credentials from the native bundle on each platform
  await TrustPin.shared.setupWithNativeBundle();
}
```

#### iOS / macOS — `TrustPin-Info.plist`

Drop a Plist into your Xcode `Runner` target so it ends up inside the host
app's main bundle (`ios/Runner/TrustPin-Info.plist`,
`macos/Runner/TrustPin-Info.plist`). Make sure the file is added to **Target
Membership** in Xcode.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
                       "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>OrganizationId</key>
  <string>your-org-id</string>
  <key>ProjectId</key>
  <string>your-project-id</string>
  <key>PublicKey</key>
  <string>LS0tLS1CRUdJTi...</string>
  <key>Mode</key>
  <string>strict</string>
</dict>
</plist>
```

| Plist key          | Required | Notes                                                     |
| ------------------ | -------- | --------------------------------------------------------- |
| `OrganizationId`   | yes      | Non-empty string                                          |
| `ProjectId`        | yes      | Non-empty string                                          |
| `PublicKey`        | yes      | Base64-encoded verification key                           |
| `Mode`             | no       | `"strict"` (default) or `"permissive"` (lowercase)        |
| `ConfigurationURL` | no       | HTTPS URL for self-hosted configs; empty treated as unset |
| `EmbeddedConfigurationFile` | no | Resource name of a bundled signed configuration (see [Embedded configuration](#embedded-configuration)) |

#### Android — `trustpin.json`

Drop a JSON file into Android's standard assets directory:
`android/app/src/main/assets/trustpin.json`. Gradle includes it in the APK
automatically — no `pubspec.yaml` declaration needed.

```json
{
  "organization_id": "your-org-id",
  "project_id": "your-project-id",
  "public_key": "LS0tLS1CRUdJTi...",
  "mode": "strict",
  "configuration_url": "https://your-server.com/pins.jws"
}
```

| JSON field          | Required | Notes                                                     |
| ------------------- | -------- | --------------------------------------------------------- |
| `organization_id`   | yes      | Non-empty string                                          |
| `project_id`        | yes      | Non-empty string                                          |
| `public_key`        | yes      | Base64-encoded verification key                           |
| `mode`              | no       | `"strict"` (default) or `"permissive"`                    |
| `configuration_url` | no       | HTTPS URL for self-hosted configs; empty treated as unset |
| `embedded_configuration_asset` | no | Asset name of a bundled signed configuration (see [Embedded configuration](#embedded-configuration)) |

#### Custom filenames

Override the per-platform filename for multi-environment setups (staging,
production, etc.):

```dart
await TrustPin.shared.setupWithNativeBundle(
  iosFileName: 'TrustPin-Staging.plist',
  macosFileName: 'TrustPin-Staging.plist',
  androidFileName: 'trustpin-staging.json',
);
```

A `null` value (the default) tells each native SDK to use its own default
(`TrustPin-Info.plist` / `trustpin.json`).

Missing, malformed, or schema-invalid files throw [TrustPinException] with
code `INVALID_PROJECT_CONFIG`.

#### Alternative: inline Dart configuration

If you cannot ship a bundled configuration file (for example, when
credentials must be resolved at runtime from a secret manager), pass a
`TrustPinConfiguration` to `setup` instead:

```dart
const config = TrustPinConfiguration(
  organizationId: 'your-org-id',
  projectId: 'your-project-id',
  publicKey: 'LS0tLS1CRUdJTi...', // Your Base64 public key
  mode: TrustPinMode.strict, // Use strict mode for production
);

await TrustPin.shared.setup(config);
```

For self-hosted configurations, pass a custom URL:

```dart
final config = TrustPinConfiguration(
  organizationId: 'your-org-id',
  projectId: 'your-project-id',
  publicKey: 'LS0tLS1CRUdJTi...',
  configurationURL: Uri.parse('https://your-server.com/pins.jws'),
);
await TrustPin.shared.setup(config);
```

#### Embedded configuration

TrustPin fetches its signed pinning configuration online and keeps the last
validated one on the device. For the one case where neither exists, the app's
**very first start while every configuration source is unreachable**, you can
ship a signed configuration inside the app as a last-resort fallback.

Download the signed configuration for your project from the TrustPin dashboard
and add it to **both** platforms under the same file name:

- **iOS / macOS**: `ios/Runner/trustpin-seed.b64` (and `macos/Runner/...`),
  added to the target's **Copy Bundle Resources**.
- **Android**: `android/app/src/main/assets/trustpin-seed.b64`.

This is **not** a Flutter asset: files listed under `assets:` in
`pubspec.yaml` live inside `flutter_assets/` and are invisible to the native
bundle/asset loaders. Ship it per platform, exactly like `TrustPin-Info.plist`
and `trustpin.json`.

Then reference it by name:

```dart
final config = TrustPinConfiguration(
  organizationId: 'your-org-id',
  projectId: 'your-project-id',
  publicKey: 'LS0tLS1CRUdJTi...',
  embeddedConfigurationFile: 'trustpin-seed.b64',
);
await TrustPin.shared.setup(config);
```

With `setupWithNativeBundle`, declare it in the platform config file instead
(`EmbeddedConfigurationFile` in the plist, `embedded_configuration_asset` in
`trustpin.json`); no Dart change needed.

**Requirements**

- **Use it only in apps protected by RASP** (runtime application
  self-protection) that guards bundled resources against modification. An
  unprotected app must not ship an embedded configuration.
- **The file must be the unmodified signed payload** from the dashboard. It is
  verified against `publicKey` during setup; a file that is missing,
  unreadable, or fails verification throws [TrustPinException] with code
  `INVALID_PROJECT_CONFIG`.
- **Regenerate it in CI on every release**, so it is never older than the app
  that ships it. Pins expire on their own schedule, and an embedded configuration
  whose pins have all expired is equivalent to having no fallback.

**Behaviour**

- It is never preferred over an online source or over a configuration the SDK
  has already fetched and validated.
- It is subject to the same integrity checks as any other configuration: a
  device that has already trusted a newer configuration will not accept an
  older embedded one.

### 3. Validate a Connection

`validateConnection` makes one call into the native SDK. The native SDK
connects to the host, runs the platform's trust evaluation and the host name
check, then checks the pins, and returns how the server was accepted. A
refused server throws a `TrustPinException`; the certificate never enters
the Dart isolate.

```dart
Future<void> checkServer(String host) async {
  try {
    final outcome = await TrustPin.shared.validateConnection(
      host,
      timeout: const Duration(seconds: 15),
    );
    print('Accepted; matched pin: ${outcome.matchedPin.name}, '
        'CA coverage: ${outcome.caCoverage.name}');
  } on TrustPinException catch (e) {
    print('Validation failed: ${e.code} - ${e.message}');
  }
}
```

- Pass the host only, in ASCII form: `api.example.com`, not
  `https://api.example.com/`. A value with a scheme, a path, a port, user
  information or whitespace is refused with `INVALID_ARGUMENTS`; an IPv6
  literal such as `::1` is accepted. Write an internationalized name in its
  `xn--` form.
- `timeout` bounds the whole operation. The native SDK uses 30 seconds when
  it is omitted, and keeps a given value between 10 and 120 seconds.
- The call checks the connection it makes. It does not check later
  connections your HTTP client opens to the same host.

### 4. (Optional) Gate startup on a validated configuration

As of 6.0.0, `setup` / `setupWithNativeBundle` are **non-blocking**: they
validate credentials locally and preload the pinning configuration in the
background. They no longer throw fetch or validation errors — those surface
fail-closed from `validateConnection` (in **both** strict and
permissive modes) or eagerly from `awaitConfiguration`.

If your app must not start networking without a validated pinning payload,
use `awaitConfiguration` as an explicit fail-closed gate and treat any error
as a hard stop:

```dart
Future<void> initializeTrustPin() async {
  await TrustPin.shared.setupWithNativeBundle(); // local validation only

  try {
    // Block until the configuration is fetched, signature-verified, and
    // accepted by the SDK's integrity check. The native side clamps the
    // timeout to its supported range (currently 10–120s).
    await TrustPin.shared.awaitConfiguration(
      timeout: const Duration(seconds: 10),
    );
  } on TrustPinException catch (e) {
    // Hard stop — do NOT fall through to an unpinned HTTP client.
    print('TrustPin configuration unavailable: ${e.code}');
    rethrow;
  }
}
```

For a synchronous, non-fetching state read (for example, to decide whether the
first request will incur a configuration wait), use `isConfigurationLoaded`:

```dart
if (await TrustPin.shared.isConfigurationLoaded) {
  // A validated payload is cached; pinned requests won't wait on a fetch.
}
```

Apps that prefer zero launch latency can skip the gate entirely — connection
validation is fail-closed and refuses traffic whenever a validated
configuration is unavailable.

> **Note:** `setup` is one-shot per instance. Calling it again throws
> `ALREADY_INITIALIZED`; use `TrustPin.instance('id')` for a separate pinning
> context.

### 5. (Optional) Record validation telemetry

`TrustPin.validationEvents` streams every definitive pin-validation verdict —
the signal apps use to record suspected machine-in-the-middle incidents in
the field and to monitor a pinning rollout:

```dart
final subscription = TrustPin.validationEvents.listen((event) {
  if (event.isFailure) {
    analytics.recordPinningIncident(
      domain: event.domain,
      code: event.error!.code, // PINS_MISMATCH, ALL_PINS_EXPIRED,
                               // DOMAIN_NOT_REGISTERED or
                               // PLATFORM_TRUST_FAILED
    );
  }
});
```

The stream is **observe-only**: by the time an event arrives the connection
has already been allowed or rejected, and nothing done with the event can
change that verdict. One stream reports verdicts from every TrustPin
instance (`event.instanceId` is `'default'` for `TrustPin.shared`). Failure
events fire only for definitive pin verdicts and carry the presented leaf
certificate as PEM in `event.certificatePem` — attacker-supplied data, so
sanitize it before rendering or forwarding. Transient conditions
(configuration fetch failures, timeouts) fail verification through the normal
error contract but produce no event.

`TrustPin.verificationOutcomes` is a separate stream with one event per
verification, accepted or rejected: whether the server was accepted, which
kind of pin matched (`event.outcome.matchedPin`) and whether the domain's
certificate authority policy matched (`event.outcome.caCoverage`). It is
observe-only too, and leaves `validationEvents` unchanged.

```dart
final outcomes = TrustPin.verificationOutcomes.listen((event) {
  analytics.recordVerification(
    domain: event.domain,
    accepted: event.outcome.isAccepted,
    matchedPin: event.outcome.matchedPin.name,
    caCoverage: event.outcome.caCoverage.name,
  );
});
```

### 6. (Optional) Route SDK logs into your logging pipeline

By default the native SDK logs to logcat (Android) and the system log
(iOS/macOS). `TrustPin.logs` redirects that output to Dart — into an in-app
console, a file logger, or crash-reporter breadcrumbs:

```dart
final subscription = TrustPin.logs.listen((event) {
  debugPrint('[TrustPin/${event.level.value}] ${event.message}');
});
```

One stream carries the output of every instance (`event.instanceId` tells
them apart). How much is logged is still set per instance with
`setLogLevel`; the stream only chooses where already-filtered messages go.

## Advanced Usage

### Integration with Dio

> **Not certificate pinning.** `TrustPinDioInterceptor` and `TrustPinHttpClient`
> check the server with `validateConnection` on a separate connection made by
> the native SDK, then send the request over Dart's own connection, which
> TrustPin does not check. A server that presents another certificate to the
> request's connection is not detected. Do not rely on them as pinning.

`TrustPinDioInterceptor` checks the server before each HTTPS request sent with Dio:

```dart
import 'package:dio/dio.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

final dio = Dio();
dio.interceptors.add(TrustPinDioInterceptor(dio: dio));

// Each HTTPS request is sent only after validateConnection accepted its host
try {
  final response = await dio.get('https://api.example.com/data');
  print('Request successful: ${response.statusCode}');
} on DioException catch (e) {
  if (e.error is TrustPinException) {
    final trustPinError = e.error as TrustPinException;
    print('TrustPin refused the server: ${trustPinError.code}');
  }
}
```

The interceptor:
1. Calls `validateConnection` for the request's host and port. The native SDK
   connects to the server and checks it on that connection.
2. Fails the request when the check refuses the server. Otherwise the request
   is sent by Dio on its own connection, which is not checked.
3. Adds the app attestation header when the app uses `trustpin_attest` (see
   [App Attestation](#app-attestation)). Passing the `dio` instance lets it
   follow redirects of those requests itself; without it, they aren't
   followed and the redirect response reaches your code.

### Integration with http package

`TrustPinHttpClient` wraps a standard `http.Client` and checks the server the same way before each HTTPS request; the request is sent by the inner client, on a connection TrustPin does not check (see the note under [Integration with Dio](#integration-with-dio)):

```dart
import 'package:http/http.dart' as http;
import 'package:trustpin_sdk/trustpin_sdk.dart';

// Create a client that checks each HTTPS host first
final client = TrustPinHttpClient.create();

// Or wrap an existing client
final client = TrustPinHttpClient(http.Client());

// Use it like a normal http.Client
final response = await client.get(Uri.parse('https://api.example.com/data'));

// Clean up when done
client.close();
```

### App Attestation

App attestation proves to your API that a request comes from your genuine
app on a genuine device. It lives in the separate
[`trustpin_attest`](trustpin_attest/README.md) package, so apps that only pin
don't take on the attestation libraries. Once it is set up, `TrustPinHttpClient`
and `TrustPinDioInterceptor` add the `TrustPin-Attestation` header to HTTPS
requests for your attested hosts, with nothing else to change:

```dart
await TrustPin.shared.setupWithNativeBundle();
await TrustPinAttest.shared.setupWithNativeBundle();
await TrustPinAttest.shared.bindToHeader('Authorization');
await TrustPinAttest.shared.prefetch();

final client = TrustPinHttpClient.create(); // checked first, and attested
```

- A header the request already carries is never replaced.
- A redirected request never carries the header to another host: the
  integrations follow redirects of attested `GET` and `HEAD` requests
  themselves, checking each hop's server with `validateConnection` and asking
  for its own header.
- For other HTTP clients, `TrustPin.shared.attestationHeaders(url, headers: …)`
  returns the headers to add, and `redirectedRequestHeaders` the headers for a
  redirect hop.
- For a sensitive operation, `TrustPinAttest.shared.assertionHeaders(digest)`
  adds an assertion bound to a digest of the request, checked by your
  verifier. See the [`trustpin_attest` README](trustpin_attest/README.md).

### Multiple Instances

Libraries or multi-tenant apps can use named instances to maintain independent
pinning configurations without conflicts:

```dart
// Create a named instance for your library
final pin = TrustPin.instance('com.mylib.networking');
await pin.setup(myLibConfig);

// Use the named instance with interceptors
dio.interceptors.add(TrustPinDioInterceptor(instance: pin));
final client = TrustPinHttpClient.create(instance: pin);
```

Calling `TrustPin.instance('id')` multiple times with the same ID returns
the same instance.

### Logging

```dart
// Debug logging for development
await TrustPin.shared.setLogLevel(TrustPinLogLevel.debug);

// Minimal logging for production
await TrustPin.shared.setLogLevel(TrustPinLogLevel.error);

// Disable all logging
await TrustPin.shared.setLogLevel(TrustPinLogLevel.none);
```

## API Reference

### TrustPin

| Member | Description |
|--------|-------------|
| `TrustPin.shared` | The shared (default) instance for most apps |
| `TrustPin.instance(id)` | Returns a named instance (for libraries / multi-tenant) |
| `setupWithNativeBundle({iosFileName?, macosFileName?, androidFileName?})` | **Recommended initializer.** Loads credentials from a platform-native bundle file (Plist on iOS/macOS, JSON asset on Android). |
| `setup(configuration)` | Alternative initializer that takes an inline [TrustPinConfiguration]. Use when credentials are resolved at runtime. Non-blocking and one-shot. |
| `awaitConfiguration({timeout?})` | Fail-closed gate: waits until the pinning configuration is fetched, signature-verified, and integrity-checked. Pairs with the non-blocking `setup`. |
| `isConfigurationLoaded` | `Future<bool>` — synchronous, non-fetching state read of whether a validated payload is currently cached. |
| `validateConnection(host, {port?, timeout?})` | Connects to `host` and checks it in the native SDK (platform trust, host name, pins). Returns a `TrustPinVerificationOutcome`; throws `TrustPinException` when the server is refused. |
| `setLogLevel(level)` | Set logging verbosity |
| `attestationHeaders(url, {method?, headers?})` | The app attestation headers to add to a request, for clients other than the built-in interceptors. Empty without `trustpin_attest`. Never throws. |
| `redirectedRequestHeaders(url, {method?, headers?})` | The headers for a redirect hop: without the attestation header, plus the one for the new URL. Never throws. |
| `TrustPin.validationEvents` | Static broadcast `Stream<TrustPinValidationEvent>` of definitive pin-validation verdicts across all instances, for field telemetry. Observe-only. |
| `TrustPin.verificationOutcomes` | Static broadcast `Stream<TrustPinOutcomeEvent>`: how each verification was decided (accepted, matched pin kind, CA coverage), across all instances. Observe-only. |
| `TrustPin.logs` | Static broadcast `Stream<TrustPinLogEvent>` of the SDK's log output across all instances. Verbosity per instance via `setLogLevel`. |

### TrustPinConfiguration

| Property | Type | Description |
|----------|------|-------------|
| `organizationId` | `String` | Your organization identifier (required) |
| `projectId` | `String` | Your project identifier (required) |
| `publicKey` | `String` | Base64-encoded public key issued by the TrustPin dashboard (required) |
| `configurationURL` | `Uri?` | Optional override for the configuration source (self-hosted setups only) |
| `mode` | `TrustPinMode` | Pinning mode (default: `strict`) |
| `embeddedConfigurationFile` | `String?` | Optional bundled signed configuration used only when every online source is unreachable. See [Embedded configuration](#embedded-configuration) |

### TrustPinMode

| Value | Description |
|-------|-------------|
| `strict` | Throws errors for unregistered domains (recommended for production) |
| `permissive` | Allows unregistered domains to bypass pinning (development/testing) |

### TrustPinLogLevel

| Value | Description |
|-------|-------------|
| `none` | No logging output |
| `error` | Only error messages |
| `info` | Errors and informational messages |
| `debug` | All messages including detailed debug information |

### HTTP Interceptors

| Class | Description |
|-------|-------------|
| `TrustPinDioInterceptor({instance?, dio?})` | Dio interceptor: checks the server with `validateConnection` before each HTTPS request and adds the app attestation header. Pass `dio` to follow redirects of attested requests. Does not pin the request's own connection |
| `TrustPinHttpClient({instance?})` | Wrapper for `http.Client` with the same check and header. Does not pin the request's own connection |

Full API documentation: [trustpin-cloud.github.io/flutter.sdk](https://trustpin-cloud.github.io/flutter.sdk/)

## Error Handling

All TrustPin operations throw `TrustPinException` on failure. Use the convenience getters to check for specific error types:

```dart
try {
  await TrustPin.shared.validateConnection('api.example.com');
} on TrustPinException catch (e) {
  if (e.isDomainNotRegistered) {
    // Domain not configured for pinning (strict mode only)
  } else if (e.isPinsMismatch) {
    // Certificate doesn't match any configured pins
  } else if (e.isAllPinsExpired) {
    // All pins for this domain have expired
  } else if (e.isPlatformTrustFailed) {
    // The system does not trust the server, or its certificate is not
    // valid for the host. Possible interception: do not retry setup.
  }
}
```

| Error Code | Getter | Description |
|------------|--------|-------------|
| `INVALID_PROJECT_CONFIG` | `isInvalidProjectConfig` | Invalid or missing credentials |
| `ALREADY_INITIALIZED` | `isAlreadyInitialized` | `setup` was called again on an already-initialized instance |
| `ERROR_FETCHING_PINNING_INFO` | `isErrorFetchingPinningInfo` | Failed to fetch pinning configuration (fail-closed in both modes) |
| `INVALID_SERVER_CERT` | `isInvalidServerCert` | The host or port is not usable, or the connection failed before the server presented a certificate |
| `PLATFORM_TRUST_FAILED` | `isPlatformTrustFailed` | The system does not trust the server's certificate chain, or the certificate is not valid for the host. Refused in every mode; treat as a possible interception, not a setup problem |
| `PINS_MISMATCH` | `isPinsMismatch` | Certificate doesn't match configured pins |
| `ALL_PINS_EXPIRED` | `isAllPinsExpired` | All pins for the domain have expired |
| `DOMAIN_NOT_REGISTERED` | `isDomainNotRegistered` | Domain not configured (strict mode) |
| `CONFIGURATION_VALIDATION_FAILED` | `isConfigurationValidationFailed` | Configuration validation failed |
| `CONFIG_INTEGRITY_FAILED` | `isConfigIntegrityFailed` | Downloaded configuration failed the SDK's integrity check |
| `FETCH_CERTIFICATE_TIMEOUT` | `isFetchCertificateTimeout` | A `validateConnection` or `awaitConfiguration` call, or a configuration wait during a handshake, exceeded its time limit. The name is kept from 7.x |
| `SETUP_IN_PROGRESS` | `isSetupInProgress` | Another `setup` call was already in flight on the same instance (Android only) |
| `LOCK_TIMEOUT` | `isLockTimeout` | The SDK could not acquire an internal lock in time; do not retry blindly (Android only) |
| `SSL_CONTEXT_SETUP_FAILED` | `isSslContextSetupFailed` | The platform TLS stack failed to initialize (Android only) |
| `UNSUPPORTED_DEVICE` | `isUnsupportedDevice` | The runtime environment is not a supported production Android device (Android only) |

## Example App

The `sample_app/` directory contains a complete example application, with the
same two tabs as the native SDKs' samples:
- **Pinning:** setup inline or from the native bundle file, a test request
  through `TrustPinHttpClient` (its host checked first, the request itself not
  pinned), validation events and logs.
- **Attestation:** `trustpin_attest` setup, a protected call to a sample API
  with a token bound to the `Authorization` header, a sensitive call with an
  assertion, sign-out, reset, the attestation state, events and logs. See [sample_app/README.md](sample_app/README.md).

Run the example:

```bash
# The sample app uses Swift Package Manager (not CocoaPods) on iOS/macOS.
# Enable Flutter's SPM integration once per machine:
flutter config --enable-swift-package-manager

cd sample_app
flutter run
```

---

<div align="center">

**Secure your Flutter apps with TrustPin SSL Certificate Pinning**

[Get Started](https://app.trustpin.cloud) | [Documentation](https://trustpin-cloud.github.io/flutter.sdk/) | [Support](mailto:support@trustpin.cloud)

</div>

---
