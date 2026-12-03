# Contributing

This repository holds two Flutter plugins, `trustpin_sdk` (repository root)
and `trustpin_attest` (`trustpin_attest/`), and the sample app
(`sample_app/`). Both plugins wrap the native TrustPin SDKs: `TrustPinKit`
and `TrustPinAttestKit` through Swift Package Manager on iOS and macOS, and
`cloud.trustpin:kotlin-sdk`, `trustpin-okhttp` and `kotlin-attest` through
Gradle on Android.

## Checks

Read [The sample app on iOS and macOS](#the-sample-app-on-ios-and-macos)
before running any `flutter` command in `sample_app/` on a Mac.

Run before every commit:

```sh
flutter pub get
dart analyze --fatal-infos lib test
flutter test
(cd trustpin_attest && flutter pub get && dart analyze --fatal-infos && flutter test)
(cd sample_app && flutter pub get && dart analyze && flutter test)
tool/check-release-manifests.sh
tool/test-check-release-manifests.sh
scripts/test-verify-action-pins.sh
```

`flutter pub get` in `sample_app/` regenerates
`sample_app/macos/Flutter/GeneratedPluginRegistrant.swift` with the plugins
in another order. Do not commit that change:
`git checkout sample_app/macos/Flutter/GeneratedPluginRegistrant.swift`.

## The sample app on iOS and macOS

From Flutter 3.49, Flutter's Swift Package Manager integration copies a
plugin whose directory name is not its package name (`trustpin_sdk`, or
`trustpin_sdk-<suffix>`) into the app's
`build/<ios|macos>/SourcePackages/<directory name>`, with
`rsync --exclude=/example/`. This repository's root is the `trustpin_sdk`
plugin, and a checkout named after the GitHub repository (`flutter.sdk`)
does not match, so the whole checkout is copied. The sample app is inside
it, in `sample_app/`, not `example/`, so the copy also takes
`sample_app/build/`, which holds the copy being written: it copies itself
again and again until the disk is full (measured: about 150 MB/s, past
5 GB in 36 s, then 88 GB). Any command that regenerates the plugin
packages starts it, on a Mac only: `flutter pub get`, `flutter test`,
`flutter run` and `flutter build` in `sample_app/`. Flutter 3.44, the
version CI uses, symlinks the plugin instead and is not affected.

With Flutter 3.49 or later, work on the sample from a checkout whose
directory is named `trustpin_sdk`, for example a worktree:

```sh
git worktree add ../trustpin_sdk <branch>
cd ../trustpin_sdk/sample_app && flutter pub get
```

A symbolic link named `trustpin_sdk` is not enough: `pub` resolves it to the
real directory name. Check after `flutter pub get` that
`sample_app/ios/Flutter/ephemeral/Packages/.packages/trustpin_sdk` points to
`<checkout>/darwin/trustpin_sdk`, not into `sample_app/build/`. If
`sample_app/build/ios/SourcePackages` or `sample_app/build/macos/SourcePackages`
exists and grows, stop the command and delete those two folders only.

## Developing against an unreleased native SDK

While a native release is not public, the plugins can be built against local
native builds. Nothing local is ever committed: the committed manifests
resolve the native SDKs only from the public `trustpin-cloud/swift.sdk`
repository and Maven Central, and `tool/check-release-manifests.sh` (run in
CI) fails on any local path. Local builds are never published.

### Kotlin (Android)

Publish the native artifacts to a local Maven repository from
`TrustPin-Kotlin.code`, with the version the plugins expect and the same
flags on every invocation:

```sh
./gradlew :android-sdk:publishReleasePublicationToMavenLocal \
  :kotlin-attest:publishReleasePublicationToMavenLocal \
  :trustpin-okhttp:publishReleasePublicationToMavenLocal \
  -PenableObfuscation=true -Pversion=8.0.0
```

Do not change the plugins' `build.gradle` files and do not install a global
init script in `~/.gradle/init.d`. Instead pass a Gradle init script with
`-I` on each invocation. The script adds the local repository for the
`cloud.trustpin` group only:

```groovy
// trustpin-local.init.gradle (keep it outside the repository)
def repo = new File("/absolute/path/to/m2").toURI()
def failOnProjectRepos = false
settingsEvaluated { settings ->
    def drm = settings.dependencyResolutionManagement
    drm.repositories.maven { url = repo; content { includeGroup "cloud.trustpin" } }
    failOnProjectRepos = drm.repositoriesMode.get().toString() == "FAIL_ON_PROJECT_REPOS"
}
allprojects {
    if (!failOnProjectRepos) {
        repositories { maven { url = repo; content { includeGroup "cloud.trustpin" } } }
    }
}
```

The plugins declare version ranges (`strictly("[8.0.0, 8.1.0)")`). Gradle
lists the versions of a `maven` repository from `maven-metadata.xml`, while a
`publishToMavenLocal` run writes `maven-metadata-local.xml` only. Make sure
each artifact directory of the local repository also has a
`maven-metadata.xml` (a copy of `maven-metadata-local.xml` is enough);
otherwise resolution reports "Could not find any version that matches".

Then, from `sample_app/android` (run `flutter build apk --config-only` once
to create the Gradle wrapper there):

```sh
# Plugin unit tests
./gradlew -I /absolute/path/to/trustpin-local.init.gradle \
  :trustpin_sdk:testDebugUnitTest :trustpin_attest:testDebugUnitTest

# The sample app (what `flutter build apk --debug` runs)
./gradlew -I /absolute/path/to/trustpin-local.init.gradle assembleDebug
```

`flutter build apk` itself cannot pass `-I` to Gradle, which is why the
sample is built with `./gradlew` here.

### Swift (iOS and macOS)

Build the XCFrameworks from `TrustPin-Swift.code` (Release configuration):

```sh
bundle exec fastlane ios build_and_sign_xcframework version:8.0.0 code_sign:false
```

Stage a local Swift package in a directory named exactly `swift.sdk`. SwiftPM
takes a path package's identity from its directory name, and the plugins
refer to `package: "swift.sdk"`. It holds `TrustPinKit.xcframework`,
`TrustPinAttestKit.xcframework` and a `Package.swift` with the same products
as the published one, each binary target given by `path:` instead of `url:`.

Then switch both plugins to it (with Flutter 3.49 or later, in a checkout
named `trustpin_sdk`: see
[The sample app on iOS and macOS](#the-sample-app-on-ios-and-macos)):

```sh
export TRUSTPIN_SWIFT_LOCAL=/absolute/path/to/swift.sdk
tool/local-native.sh on       # both Package.swift files point to $TRUSTPIN_SWIFT_LOCAL
tool/local-native.sh status
(cd sample_app && flutter build ios --simulator --no-codesign && flutter build macos --debug)
tool/local-native.sh off      # back to the published swift.sdk, byte for byte
```

`on` replaces the `swift.sdk` dependency line of
`darwin/trustpin_sdk/Package.swift` and
`trustpin_attest/darwin/trustpin_attest/Package.swift` with a
`.package(path:)` line and keeps the original line in a
`// local-native:` comment; `off` restores it. Both files change or neither
does. **The committed state is OFF**: run `tool/local-native.sh off` and
`tool/check-release-manifests.sh` before committing.
