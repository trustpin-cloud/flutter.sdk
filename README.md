# TrustPin SDK for Flutter

[![pub package](https://img.shields.io/pub/v/trustpin_sdk.svg)](https://pub.dev/packages/trustpin_sdk)
[![documentation](https://img.shields.io/badge/documentation-GitHub%20Pages-blue)](https://trustpin-cloud.github.io/flutter.sdk/)
[![platform](https://img.shields.io/badge/platform-flutter-blue)](https://flutter.dev)
[![platform](https://img.shields.io/badge/platform-dart-blue)](https://dart.dev)

A Flutter plugin for **[TrustPin](https://trustpin.cloud)** certificate pinning.
It protects your app's HTTPS connections against man-in-the-middle (MITM)
attacks by checking servers against a signed, remotely managed pinning
configuration.

> Get started at [TrustPin.cloud](https://trustpin.cloud) | Manage your certificates in the [Cloud Console](https://app.trustpin.cloud) | Read the guides at [docs.trustpin.cloud](https://docs.trustpin.cloud)

## Table of Contents

- [Installation](#installation)
- [Migrating to 8.0.0](#migrating-to-800)
- [Platform Setup](#platform-setup)
- [Quick Start](#quick-start)
- [Pinned HTTP Clients](#pinned-http-clients)
- [Advanced Usage](#advanced-usage)
- [API Reference](#api-reference)
- [Error Handling](#error-handling)
- [Example App](#example-app)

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
> only.** Flutter 3.44 is the first
> stable release with Swift Package Manager on by default; if you turned it
> off, turn it back on:
> ```bash
> flutter config --enable-swift-package-manager
> ```

## Migrating to 8.0.0

8.0.0 requires the TrustPin native SDKs 8.0.x, and `trustpin_attest` 8.0.x
with it. Going back from 8.0.0 to a 7.x release of this package is not
supported.

- **`TrustPinDioInterceptor` is removed.** Remove it from `dio.interceptors`
  and set `dio.httpClientAdapter = TrustPinDioAdapter()` instead. Settings
  made on Dio's own adapter no longer apply.
- **`TrustPinHttpClient` no longer wraps another client:**
  `TrustPinHttpClient(http.Client())` does not compile. Use
  `TrustPinHttpClient()` or `TrustPinHttpClient(instance: pin)`;
  `TrustPinHttpClient.create()` still works. Settings of the client you
  wrapped no longer apply.
- **`verify` and `fetchCertificate` are removed.** To check a server, call
  `validateConnection`; to protect a request, send it through
  `TrustPinHttpClient` or `TrustPinDioAdapter`.
- **`validateConnection` returns a `TrustPinVerificationOutcome`** instead of
  nothing. Code that ignores the value needs no change.
- **`validateConnection` takes a host name or an IP address.**
- **New error codes:** `PLATFORM_TRUST_FAILED`, `HANDSHAKE_REJECTED` and
  `INSECURE_REDIRECT`. Code that switches over error codes needs the new
  cases.
- **Server validation is stricter** and applies in every mode, `permissive`
  included.
- **macOS, and iPhone and iPad apps on a Mac with Apple silicon:** the app
  must be signed with its own App ID. See
  [macOS Requirements](#macos-requirements).
- **Android:** OkHttp 4.12.0 or later.

## Platform Setup

### iOS Requirements

- **Minimum iOS Version**: 15.0+
- **Xcode**: 26.3+
- **Swift**: 6.1+
- **Native Dependencies**: TrustPinKit 8.0.x, through Swift Package Manager

An iPhone or iPad app that also runs on a Mac with Apple silicon must be
signed there as described under [macOS Requirements](#macos-requirements).

### macOS Requirements

- **Minimum macOS Version**: 13.0+
- **Xcode**: 26.3+
- **Swift**: 6.1+
- **Native Dependencies**: TrustPinKit 8.0.x, through Swift Package Manager

> Set `MACOSX_DEPLOYMENT_TARGET = 13.0` (or higher; `IPHONEOS_DEPLOYMENT_TARGET
> = 15.0` on iOS) in your Xcode project's build settings. Before building from
> Xcode, run `flutter build macos --config-only` (or
> `flutter build ios --config-only`), or Xcode reports "The package product
> 'trustpin-sdk-product' requires minimum platform version 13.0".

For sandboxed macOS apps, add the network client entitlement:

```xml
<!-- In DebugProfile.entitlements and Release.entitlements -->
<key>com.apple.security.network.client</key>
<true/>
```

**Signing.** On macOS the app must be signed with the application identifier
entitlement of its own App ID, in every build configuration you run (Debug,
Profile and Release). Select a development team for the Runner target in
Xcode (**Signing & Capabilities**); automatic signing then signs with a
provisioning profile that carries the entitlement. Developer ID apps can have
the entitlement through a provisioning profile. An app with a legacy App ID
prefix lists `$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)` first.

Flutter's macOS template signs ad hoc until a development team is selected.
An app signed ad hoc, or without the entitlement, fails setup with
`CONFIG_INTEGRITY_FAILED`.

### Android Requirements

- **Minimum SDK**: API 25 (Android 7.1)+
- **Compile SDK**: API 36
- **Kotlin**: 2.2.0+
- **Native Dependencies**: TrustPin Kotlin SDK 8.0.x and its OkHttp integration, with OkHttp 4.12.0 or later (automatically configured via Gradle)

> Apps consuming the plugin must declare `minSdk >= 25` in their
> `android/app/build.gradle`.

### Network Permissions

The SDK requires network access to fetch its pinning configuration.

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
This keeps credentials out of your Dart code.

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

You can ship a signed configuration inside the app as a last-resort fallback
for a first start without network access.

Download the signed configuration for your project from the TrustPin dashboard
and add it to **both** platforms under the same file name:

- **iOS / macOS**: `ios/Runner/trustpin-seed.b64` (and `macos/Runner/...`),
  added to the **Runner** target's **Copy Bundle Resources** on each platform.
- **Android**: `android/app/src/main/assets/trustpin-seed.b64`.

This is **not** a Flutter asset: do not list it under `assets:` in
`pubspec.yaml`. Ship it per platform, exactly like `TrustPin-Info.plist`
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

- **Use it only in apps protected by RASP** (runtime application
  self-protection).
- **Ship the unmodified signed file** from the dashboard. A file that is
  missing or not accepted throws [TrustPinException] with code
  `INVALID_PROJECT_CONFIG`.
- **Regenerate it in CI on every release.**

### 3. Validate a Connection

`validateConnection` connects to a host, checks the server in the native SDK
and returns how it was accepted. A refused server throws a
`TrustPinException`.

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

- Pass a host name or an IP address, such as `api.example.com`.
- The call checks the connection it makes, not later connections your HTTP
  client opens: send requests through the
  [pinned HTTP clients](#pinned-http-clients) to pin them.

### 4. (Optional) Gate startup on a validated configuration

`setup` / `setupWithNativeBundle` are **non-blocking**: they validate
credentials locally and load the pinning configuration in the background.
Fetch and validation errors surface from `validateConnection`, the pinned
clients, or `awaitConfiguration`.

If your app must not start networking without a validated pinning
configuration, use `awaitConfiguration` as a gate and treat any error as a
hard stop:

```dart
Future<void> initializeTrustPin() async {
  await TrustPin.shared.setupWithNativeBundle(); // local validation only

  try {
    // Block until a validated configuration is available.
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

To check, without fetching, whether a validated configuration is already
available, use `isConfigurationLoaded`:

```dart
if (await TrustPin.shared.isConfigurationLoaded) {
  // A validated configuration is available.
}
```

> **Note:** `setup` is one-shot per instance. Calling it again throws
> `ALREADY_INITIALIZED`; use `TrustPin.instance('id')` for a separate pinning
> context.

### 5. (Optional) Record validation telemetry

`TrustPin.validationEvents` streams pin-validation verdicts, for recording
suspected interception in the field and monitoring a pinning rollout:

```dart
final subscription = TrustPin.validationEvents.listen((event) {
  if (event.isFailure) {
    analytics.recordPinningIncident(
      domain: event.domain,
      code: event.error!.code, // for example PINS_MISMATCH
    );
  }
});
```

The stream is **observe-only**: nothing done with an event changes the
verdict. One stream reports verdicts from every TrustPin instance
(`event.instanceId` is `'default'` for `TrustPin.shared`). A failure event
carries the presented certificate in `event.certificatePem`; treat it as
untrusted data.

`TrustPin.verificationOutcomes` is a separate stream with one event per
verification: whether the server was accepted, which kind of pin matched
(`event.outcome.matchedPin`) and whether the domain's certificate authority
policy matched (`event.outcome.caCoverage`). It is observe-only too.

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
`setLogLevel`.

## Pinned HTTP Clients

`TrustPinHttpClient` (package:http) and `TrustPinDioAdapter` (Dio) send each
request through the platform's HTTP client, with TrustPin pinning every
`https` connection, redirects included. Call `setup` (or
`setupWithNativeBundle`) on the instance first.

### package:http

```dart
import 'package:trustpin_sdk/trustpin_sdk.dart';

final client = TrustPinHttpClient();

try {
  final response = await client.get(Uri.parse('https://api.example.com/data'));
  print('HTTP ${response.statusCode}');
} on TrustPinException catch (e) {
  // The server was refused (PINS_MISMATCH, PLATFORM_TRUST_FAILED, ...),
  // or TrustPin could not verify it.
  print('TrustPin refused the request: ${e.code}');
}

client.close(); // cancels this client's requests in flight
```

### Dio

```dart
import 'package:dio/dio.dart';
import 'package:trustpin_sdk/trustpin_sdk.dart';

final dio = Dio()..httpClientAdapter = TrustPinDioAdapter();

try {
  final response = await dio.get('https://api.example.com/data');
  print('HTTP ${response.statusCode}');
} on DioException catch (e) {
  if (e.error case TrustPinException(:final code)) {
    // DioExceptionType.badCertificate: the server was refused.
    // connectionError: TrustPin could not verify it.
    print('TrustPin refused the request: $code');
  }
}
```

Set the adapter instead of Dio's own (`IOHttpClientAdapter`); interceptors
for other purposes (logging, authentication, retries) keep working.

### What is pinned

- **Pinned:** every `https` request sent with `TrustPinHttpClient` or a Dio
  instance whose adapter is `TrustPinDioAdapter`, redirects included.
- **Not pinned:** WebSockets and other `dart:io` sockets, `dart:io`
  `HttpClient`, `IOClient`, Dio's default adapter, and other HTTP clients.
- **Platforms:** Android, iOS and macOS. The plugin has no implementation for
  web, Windows or Linux.
- **Background isolates:** the clients work in a background isolate once it
  has called `BackgroundIsolateBinaryMessenger.ensureInitialized` with the
  root isolate's `RootIsolateToken`.

Requests go through the platform's HTTP client, not Dart's `HttpClient`, so
some behaviour can differ from Dart's own clients. See
[docs.trustpin.cloud](https://docs.trustpin.cloud) for details.

## Advanced Usage

### App Attestation

App attestation proves to your API that a request comes from your genuine
app on a genuine device. It lives in the separate
[`trustpin_attest`](trustpin_attest/README.md) package. Once it is set up,
`TrustPinHttpClient` and `TrustPinDioAdapter` add the `TrustPin-Attestation`
header to HTTPS requests for your attested hosts:

```dart
await TrustPin.shared.setupWithNativeBundle();
await TrustPinAttest.shared.setupWithNativeBundle();
await TrustPinAttest.shared.bindToHeader('Authorization');
await TrustPinAttest.shared.prefetch();

final client = TrustPinHttpClient(); // pinned, and attested
```

For other HTTP clients, `TrustPin.shared.attestationHeaders(url, headers: …)`
returns the headers to add, and `redirectedRequestHeaders` the headers for a
redirect hop. TrustPin does not pin those clients. See the
[`trustpin_attest` README](trustpin_attest/README.md).

### Multiple Instances

Libraries or multi-tenant apps can use named instances to maintain independent
pinning configurations without conflicts:

```dart
// Create a named instance for your library
final pin = TrustPin.instance('com.mylib.networking');
await pin.setup(myLibConfig);

// Send through the named instance's pinned client
final client = TrustPinHttpClient(instance: pin);
final dio = Dio()..httpClientAdapter = TrustPinDioAdapter(instance: pin);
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
| `setupWithNativeBundle({iosFileName?, macosFileName?, androidFileName?})` | **Recommended initializer.** Loads credentials from a platform-native file (Plist on iOS/macOS, JSON asset on Android) |
| `setup(configuration)` | Initializes with an inline [TrustPinConfiguration]. Non-blocking and one-shot |
| `awaitConfiguration({timeout?})` | Waits until a validated pinning configuration is available |
| `isConfigurationLoaded` | `Future<bool>`: whether a validated configuration is available, without fetching |
| `validateConnection(host, {port?, timeout?})` | Connects to `host` and checks the server. Returns a `TrustPinVerificationOutcome`; throws `TrustPinException` when the server is refused |
| `setLogLevel(level)` | Sets logging verbosity |
| `attestationHeaders(url, {method?, headers?})` | The app attestation headers to add to a request sent with another HTTP client. Empty without `trustpin_attest`. Never throws |
| `redirectedRequestHeaders(url, {method?, headers?})` | The headers for a redirect hop of such a request. Never throws |
| `TrustPin.validationEvents` | Static `Stream<TrustPinValidationEvent>` of pin-validation verdicts across all instances. Observe-only |
| `TrustPin.verificationOutcomes` | Static `Stream<TrustPinOutcomeEvent>` of verification outcomes across all instances. Observe-only |
| `TrustPin.logs` | Static `Stream<TrustPinLogEvent>` of the SDK's log output across all instances |

### TrustPinConfiguration

| Property | Type | Description |
|----------|------|-------------|
| `organizationId` | `String` | Your organization identifier (required) |
| `projectId` | `String` | Your project identifier (required) |
| `publicKey` | `String` | Base64-encoded public key issued by the TrustPin dashboard (required) |
| `configurationURL` | `Uri?` | Optional override for the configuration source (self-hosted setups only) |
| `mode` | `TrustPinMode` | Pinning mode (default: `strict`) |
| `embeddedConfigurationFile` | `String?` | Optional bundled signed configuration, used as a last-resort fallback. See [Embedded configuration](#embedded-configuration) |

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

### TrustPinVerificationOutcome

| Property | Type | Description |
|----------|------|-------------|
| `isAccepted` | `bool` | Whether the server was accepted |
| `matchedPin` | `TrustPinMatchedPin` | The kind of pin that matched: `leafCertificate`, `leafKey`, `issuerKey`, `rootKey` or `noPin` |
| `caCoverage` | `TrustPinCACoverage` | Whether the domain's certificate authority policy matched |

### Pinned HTTP Clients

| Class | Description |
|-------|-------------|
| `TrustPinHttpClient({instance?})` | A pinned `http.Client` that also adds the app attestation header. `TrustPinHttpClient.create({instance?})` is the same |
| `TrustPinDioAdapter({instance?})` | A pinned Dio `HttpClientAdapter`: `Dio()..httpClientAdapter = TrustPinDioAdapter()` |
| `TrustPinStreamedResponse` | The response of `TrustPinHttpClient.send`; `url` is the final URL after redirects |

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
    // The system does not trust the server. Possible interception.
  }
}
```

With `TrustPinDioAdapter`, the `TrustPinException` is the `error` of the
`DioException`.

| Error Code | Getter | Description |
|------------|--------|-------------|
| `INVALID_ARGUMENTS` | | An argument was not valid |
| `INVALID_PROJECT_CONFIG` | `isInvalidProjectConfig` | Invalid or missing credentials, or the instance was not set up |
| `ALREADY_INITIALIZED` | `isAlreadyInitialized` | `setup` was called again on an already-initialized instance |
| `ERROR_FETCHING_PINNING_INFO` | `isErrorFetchingPinningInfo` | The pinning configuration could not be fetched |
| `INVALID_SERVER_CERT` | `isInvalidServerCert` | The connection to the server failed |
| `PLATFORM_TRUST_FAILED` | `isPlatformTrustFailed` | The system does not trust the server. Treat as a possible interception |
| `HANDSHAKE_REJECTED` | `isHandshakeRejected` | Pinned clients: TrustPin refused the server |
| `INSECURE_REDIRECT` | `isInsecureRedirect` | Pinned clients: an insecure redirect was refused |
| `PINS_MISMATCH` | `isPinsMismatch` | Certificate doesn't match configured pins |
| `ALL_PINS_EXPIRED` | `isAllPinsExpired` | All pins for the domain have expired |
| `DOMAIN_NOT_REGISTERED` | `isDomainNotRegistered` | Domain not configured (strict mode) |
| `CONFIGURATION_VALIDATION_FAILED` | `isConfigurationValidationFailed` | Configuration validation failed |
| `CONFIG_INTEGRITY_FAILED` | `isConfigIntegrityFailed` | The configuration was not accepted. On macOS, check [signing](#macos-requirements) |
| `FETCH_CERTIFICATE_TIMEOUT` | `isFetchCertificateTimeout` | The operation timed out |
| `SETUP_IN_PROGRESS` | `isSetupInProgress` | Another `setup` call is in progress on the same instance (Android only) |
| `LOCK_TIMEOUT` | `isLockTimeout` | An internal operation timed out (Android only) |
| `SSL_CONTEXT_SETUP_FAILED` | `isSslContextSetupFailed` | The platform TLS stack failed to initialize (Android only) |
| `UNSUPPORTED_DEVICE` | `isUnsupportedDevice` | The device is not supported (Android only) |

## Example App

The `example/` directory contains a complete example application with two
tabs: **Pinning** (setup, pinned requests, `validateConnection`, events and
logs) and **Attestation** (`trustpin_attest` setup, protected and sensitive
calls, events and logs). See [example/README.md](example/README.md).

Run the example:

```bash
# The sample app uses Swift Package Manager on iOS/macOS.
# Enable Flutter's SPM integration once per machine:
flutter config --enable-swift-package-manager

cd example
flutter run
```

---

<div align="center">

**Secure your Flutter apps with TrustPin SSL Certificate Pinning**

[Get Started](https://app.trustpin.cloud) | [Guides](https://docs.trustpin.cloud) | [API Documentation](https://trustpin-cloud.github.io/flutter.sdk/) | [Support](mailto:support@trustpin.cloud)

</div>

---
