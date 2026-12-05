# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [8.0.0]

Requires the native attestation modules 8.0.x and `trustpin_sdk` 8.0.x,
released together. Going back from 8.0.0 to a 7.x release of this package is
not supported.

### Changed

- **Breaking:** attested hosts are written in ASCII form: an internationalized
  name in its `xn--` form, in `TrustPin-Info.plist`, `trustpin.json` and
  `TrustPinAttestConfiguration`. A host written in Unicode makes setup fail
  with `INVALID_CONFIGURATION`, and a request whose host is written in Unicode
  is not attested.
- **Breaking:** the `TrustPin-Attestation` header is added by `trustpin_sdk`'s
  pinned clients, `TrustPinHttpClient` and `TrustPinDioAdapter`, inside the
  platform's HTTP client; it no longer appears in the request headers Dart
  sees. `TrustPinDioInterceptor` is removed: set
  `dio.httpClientAdapter = TrustPinDioAdapter()`. Each redirect hop gets the
  header for its own URL.
- Native dependencies: TrustPinAttestKit and TrustPinKit
  `.upToNextMinor(from: "8.0.0")`; `cloud.trustpin:kotlin-attest` and
  `cloud.trustpin:kotlin-sdk` `strictly("[8.0.0, 8.1.0)")`. `trustpin_sdk`
  `>=8.0.0 <8.1.0`.
- Calls to your verifier are pinned with the behaviour of `trustpin_sdk`
  8.0.0; see its README, "Migrating to 8.0.0".
- Android: the plugin no longer applies the Kotlin Gradle plugin itself.
  Flutter's Gradle plugin applies it, and an app on Android Gradle plugin 9
  with built-in Kotlin builds the plugin with that.

## [7.1.1]

### Changed

- Documentation: the minimum attestation verifier is verifier 1.0.0 or later
  (contract version 2). No behaviour change: an older verifier is still
  refused with `VERIFIER_INCOMPATIBLE`.
- Android: requires the native attestation module 7.1.1 or later, released together
  with `trustpin_sdk` 7.1.1.

## [7.1.0] - 2026-11-02

### Added

- First release: TrustPin app attestation for Flutter on iOS, macOS and
  Android, a thin wrapper of the native attestation modules 7.1.x
  (`TrustPinAttestKit`, `cloud.trustpin:kotlin-attest`). Requires Flutter
  3.44.0 or later, and a verifier at contract version 2 or newer (verifier
  0.2.2 or later); iOS and macOS use Swift Package Manager only.
- `TrustPinAttest.shared` and `TrustPinAttest.instance(id)`, paired with the
  `trustpin_sdk` pinning instances: `setup`, `setupWithNativeBundle`,
  `prefetch`, `getToken`, `attestationHeaders`, `bindToHeader`,
  `setTokenBinding`, `state`, `stateChanges`, `reset`, `setLogLevel` and
  `TrustPinAttest.logs`.
- `assertionHeaders(payloadDigest)` and `TrustPinAttest.assertionHeaderName`:
  the token and an assertion for one sensitive operation, bound to a digest of
  your choice and checked by your verifier.
- `events`: structured events for monitoring (`TrustPinAttestEvent`), with
  durations, waits, counts and reasons, never a token, key or device
  identifier.
- Error codes `VERIFIER_INCOMPATIBLE` (the verifier is too old) and
  `INVALID_DIGEST`.
- Once set up, `trustpin_sdk`'s `TrustPinHttpClient` and
  `TrustPinDioInterceptor` add the `TrustPin-Attestation` header to HTTPS
  requests for the attested hosts.
- Debug tokens from the build (`TrustPinAttestConfiguration.debugToken`), used
  on the iOS simulator and in debuggable Android builds, never sent in release
  builds.
