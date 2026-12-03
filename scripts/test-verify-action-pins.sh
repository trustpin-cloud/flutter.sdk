#!/usr/bin/env bash
#
# Offline self-test of scripts/ci/verify-action-pins.sh against the fixture
# workflows of scripts/fixtures/verify-action-pins/. Both lookups are stubs
# (VERIFY_ACTION_PINS_LS_REMOTE, VERIFY_ACTION_PINS_CURL), so the test makes
# no network connection. It runs on every pull request and before the online
# check of the weekly and docs workflows.
#
#   lightweight           lightweight tag = pin on both sources; subpath
#                         action, duplicate pin, local uses, `uses:` text in
#                         run strings and block scalars, a comment, a .yaml → exit 0
#   annotated             annotated tag, peeled commit = pin on both  → exit 0
#   annotated-tag-object  annotated tag, pin = the tag object         → exit 1
#   mismatch              tag resolves to another commit              → exit 1, action named
#   disagree-api          ls-remote confirms, the REST API does not   → exit 1
#   disagree-git          the REST API confirms, ls-remote does not   → exit 1
#   missing-tag           no such tag on the repository               → exit 1, action named
#   lookup-failure        git ls-remote exits non-zero                → exit 1
#   timeout               git ls-remote hangs past the timeout        → exit 1
#   api-failure           the REST API request fails                  → exit 1
#   api-timeout           the REST API request hangs past the timeout → exit 1
#   api-junk              the REST API answers unexpected content     → exit 1
#   unreadable            uses values that are not pins               → exit 1, each line named
#   unread-key            `uses` keys in flow, quoted, spaced, tagged,
#                         anchored or explicit-key form               → exit 1, each line named
#   yaml-only             uses keys only a YAML parser reads (escaped
#                         key, key hidden past a misread block scalar)
#                         → exit 1 through the YAML cross-check
#   yaml <form>           one workflow per YAML spelling a line reader
#                         misses, written at run time (escaped key,
#                         `? |-` key, alias key, key after a fake block-
#                         scalar header, bare CR, NEL, LS, PS, a second
#                         document, `Uses:`/`USES:`, a pin read inside a
#                         quoted scalar, no YAML, a duplicate, merged
#                         or alias-merged `uses` key, an escaped
#                         RUBYOPT key, an alias bomb)                 → exit 1
#   steering env line     an env key VERIFY_ACTION_PINS_RUBY          → exit 1, line named
#   steering comment      a comment naming RUBYOPT                    → exit 0
#   C locale              LC_ALL=C LANG=C                             → exit 0
#   no-ruby               the YAML parser is missing                  → exit 1
#   silent / wrong-count  a ruby stand-in exits 0 without the exact
#   ruby stand-in         report line (nothing, or another count)     → exit 1
#   hostile ruby env      RUBYOPT/RUBYLIB/GEM_PATH/GEM_HOME set; a ruby
#                         that runs only with --disable-gems and none
#                         of them                                     → exit 0
#   empty                 no workflow file                            → exit 1
#   --offline             the guard alone: no lookup is ever made     → same verdicts on the rules
#
# Written for bash 3.2.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/ci/verify-action-pins.sh"
FIXTURES="$ROOT/scripts/fixtures/verify-action-pins"
export VERIFY_ACTION_PINS_LS_REMOTE="$FIXTURES/stub-ls-remote.sh"
export VERIFY_ACTION_PINS_CURL="$FIXTURES/stub-curl.sh"
# The curl stub fails if this value ever appears on its command line.
export GH_TOKEN="test-token-must-not-reach-argv"
EMPTY="$(mktemp -d)"
EVASION="$(mktemp -d)"
trap 'rm -rf "$EMPTY" "$EVASION"' EXIT

failures=0
expect() {  # expect <name> <expected exit> <must-contain or ""> -- <script args...>
    local name="$1" want="$2" needle="$3"; shift 4
    local out code=0
    out="$("$SCRIPT" "$@" 2>&1)" || code=$?
    if [[ "$code" != "$want" ]]; then
        echo "FAIL  $name: exit $code, expected $want"; printf '%s\n' "$out"; failures=$((failures + 1)); return
    fi
    if [[ -n "$needle" && "$out" != *"$needle"* ]]; then
        echo "FAIL  $name: output does not mention: $needle"; printf '%s\n' "$out"; failures=$((failures + 1)); return
    fi
    echo "pass  $name"
}

A=1111111111111111111111111111111111111111

# Online mode (stubbed lookups).
expect "lightweight"          0 "verified 2 pin(s)"                                     -- "$FIXTURES/lightweight"
expect "annotated"            0 "verified 1 pin(s)"                                     -- "$FIXTURES/annotated"
expect "annotated-tag-object" 1 "example/annotated@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v2.0.0: git ls-remote: tag v2.0.0 is commit cccc" -- "$FIXTURES/annotated-tag-object"
expect "mismatch"             1 "example/mismatch@$A # v3.0.0: git ls-remote: tag v3.0.0 is commit 2222" -- "$FIXTURES/mismatch"
expect "mismatch (api)"       1 "example/mismatch@$A # v3.0.0: GitHub API: tag v3.0.0 is commit 2222" -- "$FIXTURES/mismatch"
expect "disagree-api"         1 "example/apidiffers@$A # v1.0.0: GitHub API: tag v1.0.0 is commit 2222" -- "$FIXTURES/disagree-api"
expect "disagree-git"         1 "example/gitdiffers@$A # v1.0.0: git ls-remote: tag v1.0.0 is commit 2222" -- "$FIXTURES/disagree-git"
expect "missing-tag"          1 "example/missing@$A # v9.9.9: git ls-remote: tag v9.9.9 not found" -- "$FIXTURES/missing-tag"
expect "missing-tag (api)"    1 "example/missing@$A # v9.9.9: GitHub API: lookup failed" -- "$FIXTURES/missing-tag"
expect "lookup-failure"       1 "example/failing@$A # v1.0.0: git ls-remote: lookup failed" -- "$FIXTURES/lookup-failure"
VERIFY_ACTION_PINS_TIMEOUT=2 \
expect "timeout"              1 "example/slow@$A # v1.0.0: git ls-remote: lookup failed" -- "$FIXTURES/timeout"
expect "api-failure"          1 "example/apifail@$A # v1.0.0: GitHub API: lookup failed" -- "$FIXTURES/api-failure"
VERIFY_ACTION_PINS_TIMEOUT=2 \
expect "api-timeout"          1 "example/apislow@$A # v1.0.0: GitHub API: lookup failed" -- "$FIXTURES/api-timeout"
expect "api-junk"             1 "example/apijunk@$A # v1.0.0: GitHub API: unexpected answer" -- "$FIXTURES/api-junk"
for line in 8 9 10 11 12 13 14 15; do
expect "unreadable line $line"   1 "ci.yml:$line:"                                        -- "$FIXTURES/unreadable"
done
for line in 10 11 12 13 14 15 18 19; do
expect "unread-key line $line"   1 "ci.yml:$line:"                                        -- "$FIXTURES/unread-key"
done
expect "yaml-only escaped"    1 'YAML reads a uses value the line check did not accept: "example/escaped@main"' -- --offline "$FIXTURES/yaml-only"
expect "yaml-only hidden"     1 'YAML reads a uses value the line check did not accept: "example/hidden@main"' -- --offline "$FIXTURES/yaml-only"

# YAML spellings of a `uses` key (or of a line break) that a line reader does
# not see. Each workflow also holds one well-formed pin, so the line check alone
# passes it (except where noted); the YAML cross-check must fail it and name the
# file. Bodies are printf %b text: \\ is one backslash, \0nnn an octal byte.
evasion() {  # evasion <name> <must-contain> <body>
    local dir="$EVASION/$1"
    mkdir -p "$dir"
    { printf 'jobs:\n  a:\n    steps:\n      - uses: example/lightweight@%s # v1.0.0\n' "$A"; printf '%b' "$3"; } > "$dir/ci.yml"
    VERIFY_ACTION_PINS_LS_REMOTE=false VERIFY_ACTION_PINS_CURL=false \
    expect "yaml $1" 1 "$2" -- --offline "$dir"
}
evasion escaped-key     'YAML reads a uses value the line check did not accept: "example/evil@main"' \
    '      - "u\\x73es": example/evil@main\n'
evasion explicit-key    'YAML reads a uses value the line check did not accept: "example/evil@main"' \
    '      - ? |-\n          uses\n        : example/evil@main\n'
evasion alias-key       'YAML reads a uses value the line check did not accept: "example/evil@main"' \
    '      - name: &k uses\n      - *k : example/evil@main\n'
evasion fake-block      'YAML reads a uses value the line check did not accept: "example/evil@main"' \
    '      - name: "x\n      run: |\n          "\n        uses: example/evil@main\n'
evasion cr              'holds a CR, NEL' \
    '      - name: x\r        uses: example/evil@main\n'
evasion nel             'holds a CR, NEL' \
    '      - name: x\0302\0205        uses: example/evil@main\n'
evasion ls              'holds a CR, NEL' \
    '      - name: x\0342\0200\0250        uses: example/evil@main\n'
evasion ps              'holds a CR, NEL' \
    '      - name: x\0342\0200\0251        uses: example/evil@main\n'
evasion multi-document  '2 YAML documents' \
    '---\nname: second\n'
evasion case-title      '.Uses: YAML reads a uses value the line check did not accept' \
    '      - Uses: example/evil@main\n'
evasion case-upper      '.USES: YAML reads a uses value the line check did not accept' \
    '      - USES: example/evil@main\n'
evasion quoted-pin      "the line check read a uses value YAML does not read as one: \"example/ghost@$A\"" \
    "      - name: \"x\n          uses: example/ghost@$A # v1.0.0\n          \"\n"
evasion not-yaml        'not readable as YAML' \
    '      - [\n'
# A value the loaded tree drops: a duplicate key, or a merged key overridden.
evasion duplicate-key   '2 uses keys in one mapping' \
    '      - "u\\x73es": example/evil@main\n        uses: ./x\n'
evasion merge-override  '2 uses keys in one mapping' \
    '      - <<: {"u\\x73es": example/evil@main}\n        uses: ./x\n'
evasion merge-alias     '2 uses keys in one mapping' \
    '      - name: &m {"u\\x73es": example/evil@main}\n      - <<: *m\n        uses: ./x\n'
# A workflow never names what steers its own pin check, in any YAML spelling.
evasion steering-escaped 'which steers the pin check' \
    '        env:\n          "RUBY\\x4fPT": x\n'
# An alias bomb (about 10^7 nodes once expanded): refused from the parse tree,
# before it is loaded, hashed or printed.
bomb='      - name: &a [x,x,x,x,x,x,x,x,x,x]\n' prev=a
for l in b c d e f g; do
    bomb+="      - name: &$l [*$prev,*$prev,*$prev,*$prev,*$prev,*$prev,*$prev,*$prev,*$prev,*$prev]\n" prev=$l
done
evasion alias-bomb      'nodes once aliases are expanded' "$bomb      - uses: *$prev\n"

# The line check refuses a workflow line that sets or mentions a variable that
# steers the check (VERIFY_ACTION_PINS_*, RUBYOPT, RUBYLIB, GEM_PATH, GEM_HOME);
# a comment may name one.
STEER="$EVASION/steering"
mkdir -p "$STEER/line" "$STEER/comment"
printf 'jobs:\n  a:\n    env:\n      VERIFY_ACTION_PINS_RUBY: "true"\n    steps:\n      - uses: example/lightweight@%s # v1.0.0\n' "$A" > "$STEER/line/ci.yml"
printf 'jobs:\n  a:\n    # RUBYOPT\n    steps:\n      - uses: example/lightweight@%s # v1.0.0\n' "$A" > "$STEER/comment/ci.yml"
VERIFY_ACTION_PINS_LS_REMOTE=false VERIFY_ACTION_PINS_CURL=false \
expect "steering env line"    1 "ci.yml:4: sets or mentions VERIFY_ACTION_PINS_, RUBYOPT, RUBYLIB, GEM_PATH or GEM_HOME, which steer the pin check" -- --offline "$STEER/line"
VERIFY_ACTION_PINS_LS_REMOTE=false VERIFY_ACTION_PINS_CURL=false \
expect "steering comment"     0 "1 pin(s) in the required form"                         -- --offline "$STEER/comment"

# The YAML cross-check reads its program as UTF-8 whatever the locale (CI
# runners, cron, env -i).
LC_ALL=C LANG=C \
expect "C locale"             0 "verified 2 pin(s)"                                     -- "$FIXTURES/lightweight"
VERIFY_ACTION_PINS_RUBY=/nonexistent/ruby \
expect "no-ruby"              1 "required tool not found: /nonexistent/ruby"           -- --offline "$FIXTURES/lightweight"
# Exit 0 is not enough: the program's exact report line with the number of
# files is required, so a stand-in that prints nothing or another count fails.
VERIFY_ACTION_PINS_RUBY=true \
expect "silent ruby stand-in" 1 "YAML cross-check failed (exit 0)"                     -- --offline "$FIXTURES/lightweight"
STUBS="$EVASION/stubs"
mkdir -p "$STUBS"
printf '#!/bin/sh\necho "YAML cross-check: ok 99"\n' > "$STUBS/count-ruby"
REAL_RUBY="$(command -v ruby)"
# Runs the real ruby only when called with --disable-gems and none of the
# variables that steer the interpreter.
cat > "$STUBS/strict-ruby" <<EOF
#!/bin/sh
[ "\$1" = --disable-gems ] || { echo "strict-ruby: called without --disable-gems" >&2; exit 3; }
if env | grep -qE '^(RUBYOPT|RUBYLIB|GEM_PATH|GEM_HOME)='; then echo "strict-ruby: steering variable set" >&2; exit 3; fi
exec "$REAL_RUBY" "\$@"
EOF
chmod +x "$STUBS/count-ruby" "$STUBS/strict-ruby"
VERIFY_ACTION_PINS_RUBY="$STUBS/count-ruby" \
expect "wrong-count ruby stand-in" 1 "YAML cross-check failed (exit 0)"                -- --offline "$FIXTURES/lightweight"
VERIFY_ACTION_PINS_RUBY="$STUBS/strict-ruby" RUBYOPT=-r/nonexistent/x RUBYLIB=/nonexistent GEM_PATH=/nonexistent GEM_HOME=/nonexistent \
expect "hostile ruby env"     0 "2 pin(s) in the required form"                         -- --offline "$FIXTURES/lightweight"
expect "empty"                1 "no workflow file"                                      -- "$EMPTY"

# Offline mode: the rules only. A lookup command that always fails proves no
# lookup is made.
VERIFY_ACTION_PINS_LS_REMOTE=false VERIFY_ACTION_PINS_CURL=false \
expect "offline lightweight"  0 "2 pin(s) in the required form"                         -- --offline "$FIXTURES/lightweight"
VERIFY_ACTION_PINS_LS_REMOTE=false VERIFY_ACTION_PINS_CURL=false \
expect "offline mismatch"     0 "1 pin(s) in the required form"                         -- --offline "$FIXTURES/mismatch"
VERIFY_ACTION_PINS_LS_REMOTE=false VERIFY_ACTION_PINS_CURL=false \
expect "offline unreadable"   1 "ci.yml:15:"                                            -- --offline "$FIXTURES/unreadable"
VERIFY_ACTION_PINS_LS_REMOTE=false VERIFY_ACTION_PINS_CURL=false \
expect "offline unread-key"   1 "ci.yml:19:"                                            -- --offline "$FIXTURES/unread-key"
expect "offline empty"        1 "no workflow file"                                      -- --offline "$EMPTY"

# The comment line of unread-key must not be reported.
out="$("$SCRIPT" --offline "$FIXTURES/unread-key" 2>&1 || true)"
if [[ "$out" == *"ci.yml:20:"* || "$out" == *"ci.yml:1:"* || "$out" == *"ci.yml:16:"* ]]; then
    echo "FAIL  unread-key: a comment or value line was reported"; printf '%s\n' "$out"; failures=$((failures + 1))
else
    echo "pass  unread-key: comments and values not reported"
fi

if (( failures > 0 )); then
    echo "❌ $failures self-test case(s) failed"
    exit 1
fi
echo "✅ verify-action-pins.sh self-test passed"
