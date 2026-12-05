#!/usr/bin/env bash
#
# Switches both plugins' Swift package dependency between the published
# swift.sdk repository and a local, unpublished TrustPinKit build.
#
#   TRUSTPIN_SWIFT_LOCAL=/abs/path/swift.sdk tool/local-native.sh on
#   tool/local-native.sh off
#   tool/local-native.sh status
#
# `on` replaces the dependency line
#     .package(url: "https://github.com/trustpin-cloud/swift.sdk", ...)
# in darwin/trustpin_sdk/Package.swift and
# trustpin_attest/darwin/trustpin_attest/Package.swift with
#     // local-native: <the original line>
#     .package(path: "$TRUSTPIN_SWIFT_LOCAL")
# `off` puts the original line back, byte for byte. Running `on` again points
# to the new directory. Both files change or neither does.
#
# TRUSTPIN_SWIFT_LOCAL must be an absolute path to a directory named
# `swift.sdk` (SwiftPM takes a path package's identity from its directory
# name, and the plugins name `package: "swift.sdk"`) that holds a
# Package.swift with the TrustPinKit and TrustPinAttestKit products.
#
# The committed state is OFF: tool/check-release-manifests.sh fails while
# either file is ON. Kotlin needs no switch here: pass a Gradle init script
# with -I per invocation (CONTRIBUTING.md).
#
# --root DIR works on another tree (used by tool/test-check-release-manifests.sh).
#
# Written for bash 3.2.

set -euo pipefail

usage() { echo "usage: [TRUSTPIN_SWIFT_LOCAL=/abs/swift.sdk] $0 on|off|status [--root DIR]" >&2; exit 2; }

[[ $# -ge 1 ]] || usage
COMMAND="$1"; shift
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --root) [[ $# -ge 2 ]] || usage; ROOT="$2"; shift 2 ;;
        *) usage ;;
    esac
done

FILES="darwin/trustpin_sdk/Package.swift trustpin_attest/darwin/trustpin_attest/Package.swift"
MARKER="// local-native: "

die() { echo "✗ $*" >&2; exit 1; }

# Writes the OFF form of $1 to stdout: each marker line becomes the original
# line again and the .package(path:) line after it is dropped. Exit 3 when a
# marker is not followed by a path line, or a path line has no marker.
restore() {
    awk -v m="$MARKER" '
        pending {
            pending = 0
            if ($0 ~ /^[ \t]*\.package\(path: /) next
            bad = 1
        }
        {
            k = index($0, m)
            if (k > 0 && substr($0, 1, k - 1) ~ /^[ \t]*$/) {
                print substr($0, 1, k - 1) substr($0, k + length(m))
                pending = 1
                next
            }
            if ($0 ~ /\.package\(path: /) bad = 1
            print
        }
        END { if (bad || pending) exit 3 }' "$1"
}

# Writes the ON form of the OFF file $1 to stdout, pointing at $2. Exit 4
# unless exactly one release dependency line is found.
switch_on() {
    LOCAL_PATH="$2" awk -v m="$MARKER" '
        /^[ \t]*\.package\(url: "https:\/\/github\.com\/trustpin-cloud\/swift\.sdk",/ {
            count++
            match($0, /^[ \t]*/)
            indent = substr($0, 1, RLENGTH)
            comma = ($0 ~ /,[ \t]*$/) ? "," : ""
            print indent m substr($0, RLENGTH + 1)
            print indent ".package(path: \"" ENVIRON["LOCAL_PATH"] "\")" comma
            next
        }
        { print }
        END { if (count != 1) exit 4 }' "$1"
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

for file in $FILES; do
    [[ -f "$ROOT/$file" ]] || die "$file: missing"
done

case "$COMMAND" in
    status)
        for file in $FILES; do
            if ! restore "$ROOT/$file" > /dev/null; then
                echo "$file: unexpected local path (not written by this script)"
            elif grep -q "$MARKER" "$ROOT/$file"; then
                echo "$file: on ($(sed -n 's/^[[:space:]]*\.package(path: "\(.*\)").*/\1/p' "$ROOT/$file"))"
            else
                echo "$file: off"
            fi
        done
        ;;
    off)
        i=0
        for file in $FILES; do
            i=$((i + 1))
            restore "$ROOT/$file" > "$WORK/$i" || die "$file: a local path this script did not write; fix it by hand"
        done
        i=0
        for file in $FILES; do
            i=$((i + 1))
            cmp -s "$WORK/$i" "$ROOT/$file" || cat "$WORK/$i" > "$ROOT/$file"
            echo "$file: off"
        done
        ;;
    on)
        local_path="${TRUSTPIN_SWIFT_LOCAL:-}"
        [[ -n "$local_path" ]] || die "set TRUSTPIN_SWIFT_LOCAL to the absolute path of the local swift.sdk directory"
        [[ "$local_path" == /* ]] || die "TRUSTPIN_SWIFT_LOCAL must be an absolute path: $local_path"
        case "$local_path" in
            *[\"\\\$]* | *$'\n'*) die "TRUSTPIN_SWIFT_LOCAL contains a character that cannot go into a Swift string" ;;
        esac
        local_path="${local_path%/}"
        [[ "$(basename "$local_path")" == "swift.sdk" ]] || die "TRUSTPIN_SWIFT_LOCAL must name a directory called swift.sdk: $local_path"
        [[ -f "$local_path/Package.swift" ]] || die "no Package.swift in $local_path"
        i=0
        for file in $FILES; do
            i=$((i + 1))
            restore "$ROOT/$file" > "$WORK/off-$i" || die "$file: a local path this script did not write; fix it by hand"
            switch_on "$WORK/off-$i" "$local_path" > "$WORK/$i" || die "$file: expected exactly one swift.sdk release dependency line"
        done
        i=0
        for file in $FILES; do
            i=$((i + 1))
            cat "$WORK/$i" > "$ROOT/$file"
            echo "$file: on ($local_path)"
        done
        echo "Remember: tool/local-native.sh off before committing."
        ;;
    *) usage ;;
esac
