#!/usr/bin/env bash
#
# Stand-in for `curl` against the GitHub REST API, used by
# scripts/test-verify-action-pins.sh through VERIFY_ACTION_PINS_CURL. Prints
# canned JSON for the fixture repositories; makes no network connection.
# The URL is the last argument. Fails when GH_TOKEN appears on the command
# line: the token must reach curl through a header file, never argv.

set -euo pipefail

for arg in "$@"; do
    if [[ -n "${GH_TOKEN:-}" && "$arg" == *"$GH_TOKEN"* ]]; then
        echo "stub: GH_TOKEN passed on the command line" >&2
        exit 3
    fi
done
url="${*: -1}"

COMMIT_A=1111111111111111111111111111111111111111
COMMIT_B=2222222222222222222222222222222222222222
COMMIT_C=cccccccccccccccccccccccccccccccccccccccc
TAG_OBJECT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
API=https://api.github.com/repos

ref() {  # ref <tag> <type> <sha>
    printf '{"ref":"refs/tags/%s","object":{"type":"%s","sha":"%s"}}\n' "$1" "$2" "$3"
}

case "$url" in
    "$API/example/lightweight/git/ref/tags/v1.0.0" | \
    "$API/example/failing/git/ref/tags/v1.0.0" | \
    "$API/example/slow/git/ref/tags/v1.0.0" | \
    "$API/example/gitdiffers/git/ref/tags/v1.0.0")
        ref v1.0.0 commit "$COMMIT_A" ;;
    "$API/example/subpath/git/ref/tags/v1.1.0")
        ref v1.1.0 commit "$COMMIT_A" ;;
    # Annotated tag: the ref names a tag object, which names the commit.
    "$API/example/annotated/git/ref/tags/v2.0.0")
        ref v2.0.0 tag "$TAG_OBJECT" ;;
    "$API/example/annotated/git/tags/$TAG_OBJECT")
        printf '{"sha":"%s","tag":"v2.0.0","object":{"type":"commit","sha":"%s"}}\n' "$TAG_OBJECT" "$COMMIT_C" ;;
    "$API/example/mismatch/git/ref/tags/v3.0.0")
        ref v3.0.0 commit "$COMMIT_B" ;;
    "$API/example/apidiffers/git/ref/tags/v1.0.0")
        ref v1.0.0 commit "$COMMIT_B" ;;
    "$API/example/missing/git/ref/tags/v9.9.9")
        echo "curl: (22) The requested URL returned error: 404" >&2
        exit 22 ;;
    "$API/example/apifail/git/ref/tags/v1.0.0")
        echo "curl: (7) Failed to connect to api.github.com port 443" >&2
        exit 7 ;;
    "$API/example/apislow/git/ref/tags/v1.0.0")
        exec sleep 30 ;;
    "$API/example/apijunk/git/ref/tags/v1.0.0")
        echo "<html>rate limited</html>" ;;
    *)
        echo "stub: no canned answer for $url" >&2
        exit 2 ;;
esac
