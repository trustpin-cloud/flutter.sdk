#!/usr/bin/env bash
#
# Offline self-test of tool/check-release-manifests.sh and tool/local-native.sh.
# No network, no Swift or Gradle run: both scripts only read and rewrite text.
#
# check-release-manifests.sh, against tool/fixtures/check-release-manifests/:
#   url                      release form on all six manifests            → exit 0
#   path                     .package(path:) in both Package.swift        → exit 1, both named
# and against variants of `url` written at run time:
#   one path                 path in the attestation Package.swift only   → exit 1, that file named
#   split path               .package( and path: on separate lines        → exit 1
#   marker                   a local-native marker comment                → exit 1
#   no release source        the swift.sdk URL dependency is missing      → exit 1
#   other swift URL          another repository or a file:// URL         → exit 1
#   gradle mavenLocal        mavenLocal() repository                      → exit 1
#   gradle file uri          maven { url = uri("file:///...") }           → exit 1
#   gradle flatDir           flatDir repository                           → exit 1
#   gradle files             implementation(files("libs/x.aar"))          → exit 1
#   gradle absolute path     a quoted absolute path                       → exit 1
#   gradle init repo         the local init script's repository name      → exit 1
#   pubspec path             path: dependency in either pubspec           → exit 1
#   other gradle file        mavenLocal in a plugin settings.gradle, an
#                            absolute path in the sample's build.gradle.kts → exit 1
#   sample settings          Flutter's own includeBuild                   → exit 0
#                            any other includeBuild                       → exit 1
#   Podfile path             pod ..., :path => in a Podfile               → exit 1
#   missing manifest         one of the six files absent                  → exit 1
#   repository               this repository as committed                 → exit 0
#
# local-native.sh, on a copy of `url`:
#   on, no variable / relative / not swift.sdk / no Package.swift /
#   a quote in the path                                                   → exit 1, nothing changed
#   on, release line missing in one file                                  → exit 1, nothing changed
#   on                                                                    → both lines local, check fails
#   on again, another directory                                           → re-pointed, one marker each
#   status                                                                → names the path
#   off                                                                   → byte-identical, check passes
#   off again                                                             → no change, exit 0
#   off, a local path without the marker                                  → exit 1
#
# Written for bash 3.2.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$ROOT/tool/check-release-manifests.sh"
LOCAL="$ROOT/tool/local-native.sh"
FIXTURES="$ROOT/tool/fixtures/check-release-manifests"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SDK_SWIFT="darwin/trustpin_sdk/Package.swift"
ATTEST_SWIFT="trustpin_attest/darwin/trustpin_attest/Package.swift"
SDK_GRADLE="android/build.gradle"
ATTEST_GRADLE="trustpin_attest/android/build.gradle"
SDK_PUBSPEC="pubspec.yaml"
ATTEST_PUBSPEC="trustpin_attest/pubspec.yaml"

failures=0
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }

expect() {  # expect <name> <expected exit> <must-contain or ""> -- <command...>
    local name="$1" want="$2" needle="$3"; shift 4
    local out code=0
    out="$("$@" 2>&1)" || code=$?
    if [[ "$code" != "$want" ]]; then
        fail "$name: exit $code, expected $want"; printf '%s\n' "$out"; return
    fi
    if [[ -n "$needle" && "$out" != *"$needle"* ]]; then
        fail "$name: output does not mention: $needle"; printf '%s\n' "$out"; return
    fi
    echo "pass  $name"
}

variant() {  # variant <name>: a fresh copy of the url fixture, path printed
    local dir="$WORK/variant-$1"
    rm -rf "$dir"; cp -R "$FIXTURES/url" "$dir"; printf '%s' "$dir"
}

append() {  # append <file> <text>: adds a line before the final line
    local file="$1" text="$2" tmp
    tmp="$(mktemp)"
    T="$text" awk '{ lines[NR] = $0 } END { for (i = 1; i < NR; i++) print lines[i]; print ENVIRON["T"]; print lines[NR] }' "$file" > "$tmp"
    mv "$tmp" "$file"
}

replace_line() {  # replace_line <file> <fixed string> <replacement>
    local file="$1" from="$2" to="$3" tmp
    tmp="$(mktemp)"
    F="$from" T="$to" awk '{ if (index($0, ENVIRON["F"])) print ENVIRON["T"]; else print }' "$file" > "$tmp"
    mv "$tmp" "$file"
}

RELEASE_URL='.package(url: "https://github.com/trustpin-cloud/swift.sdk"'

# --- check-release-manifests.sh --------------------------------------------

expect "url" 0 "" -- "$CHECK" "$FIXTURES/url"
expect "path (sdk named)" 1 "$SDK_SWIFT" -- "$CHECK" "$FIXTURES/path"
expect "path (attest named)" 1 "$ATTEST_SWIFT" -- "$CHECK" "$FIXTURES/path"

d="$(variant one-path)"
replace_line "$d/$ATTEST_SWIFT" "$RELEASE_URL" '        .package(path: "../../../local/swift.sdk"),'
expect "one path" 1 "$ATTEST_SWIFT" -- "$CHECK" "$d"

d="$(variant split-path)"
replace_line "$d/$SDK_SWIFT" "$RELEASE_URL" '        .package(
            path: "/tmp/swift.sdk"
        ),
        .package(url: "https://github.com/trustpin-cloud/swift.sdk", .upToNextMinor(from: "8.0.0"))'
expect "split path" 1 "$SDK_SWIFT" -- "$CHECK" "$d"

d="$(variant marker)"
append "$d/$SDK_SWIFT" '// local-native: left behind'
expect "marker" 1 "local-native" -- "$CHECK" "$d"

d="$(variant no-release-source)"
replace_line "$d/$SDK_SWIFT" "$RELEASE_URL" ''
expect "no release source" 1 "$SDK_SWIFT" -- "$CHECK" "$d"

d="$(variant other-swift-url)"
replace_line "$d/$ATTEST_SWIFT" "$RELEASE_URL" '        .package(url: "file:///tmp/swift.sdk", .upToNextMinor(from: "8.0.0")),'
expect "other swift URL" 1 "$ATTEST_SWIFT" -- "$CHECK" "$d"

d="$(variant gradle-maven-local)"
replace_line "$d/$SDK_GRADLE" "mavenCentral()" '        mavenCentral()
        mavenLocal()'
expect "gradle mavenLocal" 1 "$SDK_GRADLE" -- "$CHECK" "$d"

d="$(variant gradle-file-uri)"
replace_line "$d/$ATTEST_GRADLE" "mavenCentral()" '        mavenCentral()
        maven { url = uri("file:///tmp/m2") }'
expect "gradle file uri" 1 "$ATTEST_GRADLE" -- "$CHECK" "$d"

d="$(variant gradle-flat-dir)"
replace_line "$d/$SDK_GRADLE" "mavenCentral()" '        mavenCentral()
        flatDir { dirs "libs" }'
expect "gradle flatDir" 1 "$SDK_GRADLE" -- "$CHECK" "$d"

d="$(variant gradle-files)"
replace_line "$d/$SDK_GRADLE" 'implementation("cloud.trustpin:kotlin-sdk") {' '        implementation(files("libs/kotlin-sdk.aar"))
        implementation("cloud.trustpin:kotlin-sdk") {'
expect "gradle files" 1 "$SDK_GRADLE" -- "$CHECK" "$d"

d="$(variant gradle-absolute)"
replace_line "$d/$ATTEST_GRADLE" "mavenCentral()" '        mavenCentral()
        maven { url "/Users/someone/m2" }'
expect "gradle absolute path" 1 "$ATTEST_GRADLE" -- "$CHECK" "$d"

d="$(variant gradle-init-repo)"
replace_line "$d/$SDK_GRADLE" "mavenCentral()" '        mavenCentral()
        maven { name = "trustpinLocalNative"; url = trustpinLocalRepo }'
expect "gradle init repo" 1 "$SDK_GRADLE" -- "$CHECK" "$d"

d="$(variant pubspec-path)"
replace_line "$d/$SDK_PUBSPEC" "http: ^1.6.0" '  http:
    path: ../http'
expect "pubspec path (sdk)" 1 "$SDK_PUBSPEC" -- "$CHECK" "$d"

d="$(variant attest-pubspec-path)"
replace_line "$d/$ATTEST_PUBSPEC" "trustpin_sdk:" '  trustpin_sdk:
    path: ..'
expect "pubspec path (attest)" 1 "$ATTEST_PUBSPEC" -- "$CHECK" "$d"

d="$(variant settings-gradle)"
printf '%s\n' 'rootProject.name = "trustpin_sdk"' 'dependencyResolutionManagement { repositories { mavenLocal() } }' > "$d/android/settings.gradle"
expect "other gradle file (plugin settings.gradle)" 1 "android/settings.gradle" -- "$CHECK" "$d"

d="$(variant sample-gradle)"
mkdir -p "$d/sample_app/android/app"
printf '%s\n' 'allprojects {' '    repositories {' '        google()' '        maven { url = uri("/Users/someone/m2") }' '    }' '}' > "$d/sample_app/android/build.gradle.kts"
expect "other gradle file (sample build.gradle.kts)" 1 "sample_app/android/build.gradle.kts" -- "$CHECK" "$d"

d="$(variant sample-flutter-include)"
mkdir -p "$d/sample_app/android"
printf '%s\n' 'pluginManagement {' '    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")' '}' > "$d/sample_app/android/settings.gradle.kts"
expect "sample settings: Flutter's own includeBuild is allowed" 0 "" -- "$CHECK" "$d"
printf '%s\n' 'includeBuild("/Users/someone/TrustPin-Kotlin.code")' >> "$d/sample_app/android/settings.gradle.kts"
expect "sample settings: another includeBuild" 1 "sample_app/android/settings.gradle.kts" -- "$CHECK" "$d"

d="$(variant podfile)"
mkdir -p "$d/sample_app/ios"
printf '%s\n' "target 'Runner' do" "  pod 'TrustPinKit', :path => '/Users/someone/swift.sdk'" 'end' > "$d/sample_app/ios/Podfile"
expect "Podfile path" 1 "sample_app/ios/Podfile" -- "$CHECK" "$d"

d="$(variant missing)"
rm "$d/$ATTEST_GRADLE"
expect "missing manifest" 1 "$ATTEST_GRADLE" -- "$CHECK" "$d"

expect "repository" 0 "" -- "$CHECK" "$ROOT"

# --- local-native.sh -------------------------------------------------------

LOCAL_A="$WORK/a/swift.sdk"
LOCAL_B="$WORK/b/swift.sdk"
mkdir -p "$LOCAL_A" "$LOCAL_B" "$WORK/c/swift.sdk" "$WORK/d/other.sdk" "$WORK/q\"q/swift.sdk"
touch "$LOCAL_A/Package.swift" "$LOCAL_B/Package.swift" "$WORK/d/other.sdk/Package.swift" "$WORK/q\"q/swift.sdk/Package.swift"

unchanged() {  # unchanged <name> <dir>: both Package.swift files equal the url fixture
    if cmp -s "$FIXTURES/url/$SDK_SWIFT" "$2/$SDK_SWIFT" && cmp -s "$FIXTURES/url/$ATTEST_SWIFT" "$2/$ATTEST_SWIFT"; then
        echo "pass  $1: unchanged"
    else
        fail "$1: a Package.swift was changed"
    fi
}

d="$(variant local)"
expect "on, no variable" 1 "TRUSTPIN_SWIFT_LOCAL" -- env -u TRUSTPIN_SWIFT_LOCAL "$LOCAL" on --root "$d"
unchanged "on, no variable" "$d"
expect "on, relative path" 1 "absolute" -- env TRUSTPIN_SWIFT_LOCAL="b/swift.sdk" "$LOCAL" on --root "$d"
unchanged "on, relative path" "$d"
expect "on, not swift.sdk" 1 "swift.sdk" -- env TRUSTPIN_SWIFT_LOCAL="$WORK/d/other.sdk" "$LOCAL" on --root "$d"
unchanged "on, not swift.sdk" "$d"
expect "on, no Package.swift" 1 "Package.swift" -- env TRUSTPIN_SWIFT_LOCAL="$WORK/c/swift.sdk" "$LOCAL" on --root "$d"
unchanged "on, no Package.swift" "$d"
expect "on, quote in path" 1 "character" -- env TRUSTPIN_SWIFT_LOCAL="$WORK/q\"q/swift.sdk" "$LOCAL" on --root "$d"
unchanged "on, quote in path" "$d"

m="$(variant local-missing-line)"
replace_line "$m/$ATTEST_SWIFT" "$RELEASE_URL" ''
cp "$m/$SDK_SWIFT" "$WORK/sdk-before"
expect "on, release line missing" 1 "$ATTEST_SWIFT" -- env TRUSTPIN_SWIFT_LOCAL="$LOCAL_A" "$LOCAL" on --root "$m"
if cmp -s "$WORK/sdk-before" "$m/$SDK_SWIFT"; then echo "pass  on, release line missing: other file unchanged"; else fail "on, release line missing: the other file was changed"; fi

expect "on" 0 "" -- env TRUSTPIN_SWIFT_LOCAL="$LOCAL_A" "$LOCAL" on --root "$d"
for f in "$SDK_SWIFT" "$ATTEST_SWIFT"; do
    if grep -qF ".package(path: \"$LOCAL_A\")" "$d/$f" && grep -qF "// local-native: $RELEASE_URL" "$d/$f"; then
        echo "pass  on: $f points to the local package"
    else
        fail "on: $f does not point to $LOCAL_A"
    fi
done
expect "on: check fails" 1 "$SDK_SWIFT" -- "$CHECK" "$d"

expect "on again" 0 "" -- env TRUSTPIN_SWIFT_LOCAL="$LOCAL_B" "$LOCAL" on --root "$d"
for f in "$SDK_SWIFT" "$ATTEST_SWIFT"; do
    markers="$(grep -c "// local-native: " "$d/$f" || true)"
    if [[ "$markers" == 1 ]] && grep -qF ".package(path: \"$LOCAL_B\")" "$d/$f" && ! grep -qF "$LOCAL_A" "$d/$f"; then
        echo "pass  on again: $f re-pointed"
    else
        fail "on again: $f not re-pointed cleanly"; cat "$d/$f"
    fi
done
expect "status" 0 "$LOCAL_B" -- "$LOCAL" status --root "$d"

expect "off" 0 "" -- "$LOCAL" off --root "$d"
unchanged "off" "$d"
expect "off: check passes" 0 "" -- "$CHECK" "$d"
expect "status off" 0 "off" -- "$LOCAL" status --root "$d"
expect "off again" 0 "" -- "$LOCAL" off --root "$d"
unchanged "off again" "$d"

x="$(variant local-unmarked)"
replace_line "$x/$SDK_SWIFT" "$RELEASE_URL" '        .package(path: "/tmp/swift.sdk")'
expect "off, unmarked local path" 1 "$SDK_SWIFT" -- "$LOCAL" off --root "$x"

if [[ "$failures" -gt 0 ]]; then
    echo "❌ $failures check(s) failed"; exit 1
fi
echo "✅ check-release-manifests.sh and local-native.sh self-test passed"
