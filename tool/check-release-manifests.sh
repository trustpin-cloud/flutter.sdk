#!/usr/bin/env bash
#
# Fails when a release manifest of trustpin_sdk or trustpin_attest refers to a
# local native build or any other local path. The committed state must
# resolve the native SDKs only from their public sources: the
# trustpin-cloud/swift.sdk repository (SwiftPM) and Maven Central (Gradle).
#
#   tool/check-release-manifests.sh [ROOT]     (ROOT defaults to this repository)
#
# Checked files, relative to ROOT; a missing file fails the check:
#   darwin/trustpin_sdk/Package.swift
#   trustpin_attest/darwin/trustpin_attest/Package.swift
#   android/build.gradle
#   trustpin_attest/android/build.gradle
#   pubspec.yaml
#   trustpin_attest/pubspec.yaml
# and every other Gradle build file (*.gradle, *.gradle.kts: the plugins'
# settings.gradle, the sample app's) and every Podfile found under ROOT,
# outside build output, tool caches and tool/fixtures.
#
# Rules (a comment-only line counts too, except where noted):
#   Package.swift  no `path:` and no `file:` on a code line; no `local-native`
#                  marker anywhere; exactly one dependency line
#                  .package(url: "https://github.com/trustpin-cloud/swift.sdk", ...)
#   build.gradle   no mavenLocal, flatDir, files(, fileTree(, includeBuild,
#                  `file:` URI, quoted absolute path, `trustpinLocalNative`
#                  repository or `local-native` marker on a code line; the
#                  same for every other Gradle file, where only Flutter's own
#                  includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")
#                  is allowed
#   Podfile        no `:path` or `path:` on a code line
#   pubspec.yaml   no `path:` on a code line
#
# Local development switches these with tool/local-native.sh (Swift) and a
# Gradle init script passed with -I (Kotlin), see CONTRIBUTING.md. Run this
# before every commit; CI runs it on every pull request.
#
# Written for bash 3.2.

set -euo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"

SWIFT_MANIFESTS="darwin/trustpin_sdk/Package.swift trustpin_attest/darwin/trustpin_attest/Package.swift"
GRADLE_MANIFESTS="android/build.gradle trustpin_attest/android/build.gradle"
PUBSPECS="pubspec.yaml trustpin_attest/pubspec.yaml"
RELEASE_SOURCE='.package(url: "https://github.com/trustpin-cloud/swift.sdk",'

problems=0
report() {  # report <file> <line number or -> <message>
    if [[ "$2" == "-" ]]; then
        echo "✗ $1: $3"
    else
        echo "✗ $1:$2: $3"
    fi
    problems=$((problems + 1))
}

# Prints "<line number>\t<line>" for each code line (comment-only lines and
# the comment part of a line removed) that matches the extended regex $2.
code_matches() {  # code_matches <file> <ERE> <comment prefix: // or #>
    RE="$2" awk -v c="$3" '
        {
            line = $0
            # Cut the comment; a "//" right after ":" is part of a URL.
            for (k = 1; k <= length(line); k++) {
                if (substr(line, k, length(c)) != c) continue
                if (c == "//" && k > 1 && substr(line, k - 1, 1) == ":") continue
                line = substr(line, 1, k - 1)
                break
            }
            if (line ~ ENVIRON["RE"]) printf "%d\t%s\n", NR, $0
        }' "$1"
}

each_match() {  # each_match <file> <ERE> <comment prefix> <message> [<allowed ERE>]
    local file="$1" n text
    while IFS=$'\t' read -r n text; do
        if [[ -n "${5:-}" ]] && [[ "$text" =~ $5 ]]; then continue; fi
        report "$file" "$n" "$4: $(echo "$text" | sed 's/^[[:space:]]*//')"
    done < <(code_matches "$ROOT/$file" "$2" "$3")
}

gradle_rules() {  # gradle_rules <file> [<allowed includeBuild ERE>]
    each_match "$1" 'mavenLocal' '//' "local Maven repository"
    each_match "$1" 'flatDir' '//' "local directory repository"
    each_match "$1" '(^|[^A-Za-z])(files|fileTree)[[:space:]]*\(' '//' "local file dependency"
    each_match "$1" 'includeBuild' '//' "included local build" "${2:-}"
    each_match "$1" 'file:' '//' "file URI"
    each_match "$1" "[\"'](/|~/|[A-Za-z]:[\\\\/])" '//' "absolute path"
    each_match "$1" 'trustpinLocalNative|local-native' '//' "local native repository"
}

# Other Gradle files and Podfiles, relative to ROOT, one per line.
other_build_files() {
    (cd "$ROOT" && find . \
        \( -name build -o -name .gradle -o -name .dart_tool -o -name .git \
           -o -name ephemeral -o -name Pods -o -name .symlinks -o -name node_modules \
           -o -path ./tool/fixtures \) -prune \
        -o -type f \( -name '*.gradle' -o -name '*.gradle.kts' -o -name Podfile \) -print \
        | sed 's|^\./||' | sort)
}
FLUTTER_INCLUDE_BUILD='^[[:space:]]*includeBuild\("\$flutterSdkPath/packages/flutter_tools/gradle"\)[[:space:]]*$'

for file in $SWIFT_MANIFESTS $GRADLE_MANIFESTS $PUBSPECS; do
    [[ -f "$ROOT/$file" ]] || report "$file" - "missing"
done

for file in $SWIFT_MANIFESTS; do
    [[ -f "$ROOT/$file" ]] || continue
    each_match "$file" 'path:' '//' "local path"
    each_match "$file" 'file:' '//' "file URL"
    while IFS= read -r n; do
        report "$file" "$n" "local-native marker (run tool/local-native.sh off)"
    done < <(grep -n 'local-native' "$ROOT/$file" | cut -d: -f1)
    count="$(code_matches "$ROOT/$file" '\.package\(url: "https://github\.com/trustpin-cloud/swift\.sdk",' '//' | wc -l | tr -d ' ')"
    if [[ "$count" != 1 ]]; then
        report "$file" - "expected exactly one $RELEASE_SOURCE ...) dependency, found $count"
    fi
done

for file in $GRADLE_MANIFESTS; do
    [[ -f "$ROOT/$file" ]] || continue
    gradle_rules "$file"
done

while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    case " $GRADLE_MANIFESTS " in *" $file "*) continue ;; esac
    case "$file" in
        Podfile | */Podfile)
            each_match "$file" '(:path|(^|[^A-Za-z_])path:)' '#' "local pod path" ;;
        *)
            gradle_rules "$file" "$FLUTTER_INCLUDE_BUILD" ;;
    esac
done < <(other_build_files)

for file in $PUBSPECS; do
    [[ -f "$ROOT/$file" ]] || continue
    each_match "$file" '(^|[[:space:]])path:' '#' "path dependency"
done

if [[ "$problems" -gt 0 ]]; then
    echo "❌ $problems problem(s): the release manifests refer to local builds or paths."
    exit 1
fi
echo "✅ Release manifests use public sources only."
