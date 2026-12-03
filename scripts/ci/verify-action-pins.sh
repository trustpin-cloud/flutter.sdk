#!/usr/bin/env bash
#
# GitHub Actions supply-chain check (owner ruling AM-227, same scheme as the
# TrustPin Swift and Kotlin SDKs): every external action of the workflows is
# pinned to the commit of an exact release tag of its official repository.
#
# Rules (both modes):
#   - Every `uses:` value is either a local path (`./...`) or exactly
#       <owner>/<repo>[/<path>]@<40 lowercase hex> # vX.Y.Z
#   - A `uses` key in any other form (flow mapping, quoted key, space before
#     the colon, tagged, anchored or explicit `?` key) fails with file and line.
#     `uses:` inside a run string, a block scalar or a comment is not a key.
#   - A workflow line that is not a comment and sets or mentions
#     VERIFY_ACTION_PINS_*, RUBYOPT, RUBYLIB, GEM_PATH or GEM_HOME fails with
#     file and line (an `env:` key anywhere in the workflows included): a
#     workflow cannot weaken its own pin check.
#   - Cross-check: every workflow is also parsed as YAML (Ruby stdlib Psych,
#     `ruby --disable-gems` with RUBYOPT, RUBYLIB, GEM_PATH and GEM_HOME unset;
#     the program is written with escapes only, so it runs under LC_ALL=C and
#     env -i). A file fails when it is not UTF-8, holds NUL, CR, NEL (U+0085),
#     LS (U+2028) or PS (U+2029), does not parse, holds other than exactly one
#     document, has more than 100000 nodes once aliases are expanded (an alias
#     bomb, refused before it is loaded), has a scalar naming one of the
#     variables above, has a mapping with more than one `uses` key (letter case
#     ignored, through aliases, every redefinition of an anchor counted, `<<`
#     merges counted; the loaded tree would keep only one value), or has a
#     `uses` key (any letter case, after alias resolution; no Ruby class
#     allowed) whose value is not a local `./` path or exactly a pin the line
#     check accepted in that file; the external `uses` values of the parse must
#     equal the pins the line check accepted there. It passes only on exit 0
#     and its exact report line `YAML cross-check: ok <number of files>`. No
#     `ruby`, no pass; a stand-in that exits 0 without that line fails.
#     The Ruby program is byte-identical in the six TrustPin repositories.
#
# Online mode (default) additionally verifies, for each distinct pin, that the
# commit equals the commit of the named tag on https://github.com/<owner>/<repo>
# by two independent sources, which must both agree with the pin:
#   1. git ls-remote <repo> refs/tags/<tag> 'refs/tags/<tag>^{}'  (peeled
#      commit for an annotated tag, else the tag's own commit);
#   2. the GitHub REST API: GET /repos/<owner>/<repo>/git/ref/tags/<tag>,
#      following tag objects through /git/tags/<sha> down to the commit.
# A missing tag, another commit, a failed or timed-out lookup, or an
# unexpected answer fails the run and names the action. No retry, no cache,
# no skip. Comparing with the tag's commit also rejects a commit that exists
# only in a fork (GitHub serves fork commits under the parent's name).
#
# Offline mode (`--offline`) applies the rules only and makes no network
# connection: that is the pull-request guard. Pull requests never run the
# online lookup; it runs in deploy-docs.yml (before the deploy job) and in
# the weekly verify-action-pins.yml.
#
# Obtaining a pin:
#   1. Pick the release tag vX.Y.Z on the action's official repository (for
#      <owner>/<repo>/<path> the repository is the first two components).
#      Never a fork, never a SHA copied from a marketplace page.
#   2. git ls-remote https://github.com/<owner>/<repo> refs/tags/<tag> 'refs/tags/<tag>^{}'
#      The commit is the `^{}` line when present (annotated tag), else the line.
#   3. Write `uses: <owner>/<repo>@<commit> # <tag>` and run this script.
#
# Usage: scripts/ci/verify-action-pins.sh [--offline] [WORKFLOW_DIR]
#   WORKFLOW_DIR defaults to .github/workflows; every *.yml and *.yaml in it is read.
# Environment:
#   GH_TOKEN                      optional; sent to the REST API (raises the
#                                 rate limit). Passed through a header file,
#                                 never on a command line.
#   VERIFY_ACTION_PINS_TIMEOUT    seconds per lookup (default 60), enforced
#                                 here (macOS has no `timeout`).
#   VERIFY_ACTION_PINS_LS_REMOTE  lookup command (default `git ls-remote`)
#   VERIFY_ACTION_PINS_CURL       HTTP command (default `curl`); the self-test
#                                 points both at stubs.
#   VERIFY_ACTION_PINS_RUBY       the YAML parser's interpreter (default `ruby`).
# Exit 0 means every rule held (and, online, every pin verified); every
# finding is printed.
#
# Written for bash 3.2 (the macOS system bash): no associative arrays, no mapfile.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OFFLINE=0
if [[ "${1:-}" == "--offline" ]]; then
    OFFLINE=1
    shift
fi
DIR="${1:-$ROOT/.github/workflows}"
TIMEOUT="${VERIFY_ACTION_PINS_TIMEOUT:-60}"
read -r -a LOOKUP <<< "${VERIFY_ACTION_PINS_LS_REMOTE:-git ls-remote}"
read -r -a CURL <<< "${VERIFY_ACTION_PINS_CURL:-curl}"
RUBY="${VERIFY_ACTION_PINS_RUBY:-ruby}"
API="https://api.github.com/repos"
# A lookup must never wait for credentials (a missing repository asks for them).
export GIT_TERMINAL_PROMPT=0
export GIT_ASKPASS=/bin/false
export SSH_ASKPASS=/bin/false

if [[ ! -d "$DIR" ]]; then
    echo "ERROR: workflow directory not found: $DIR" >&2
    exit 1
fi
if ! [[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: VERIFY_ACTION_PINS_TIMEOUT must be a positive number of seconds" >&2
    exit 1
fi
need=("$RUBY")
(( OFFLINE )) || need+=(jq "${LOOKUP[0]}" "${CURL[0]}")
for tool in "${need[@]}"; do
    if ! command -v "$tool" > /dev/null 2>&1; then
        echo "ERROR: required tool not found: $tool" >&2
        exit 1
    fi
done

PIN_RE='^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(/[^@[:space:]]+)?@([0-9a-f]{40})[[:space:]]+#[[:space:]]+(v[0-9]+\.[0-9]+\.[0-9]+)$'
LOCAL_RE='^\./[A-Za-z0-9_./-]+([[:space:]]+#.*)?$'
USES_RE='^[[:space:]]*(-[[:space:]]+)?uses:(.*)$'
# A `uses` key in a form USES_RE does not read (flow mapping, quoted key, space
# before the colon, tagged or anchored entry, explicit key) fails rather than
# escape the check.
UNREAD_KEY_RE="(^|[{,]|(^|[[:space:]])[?-])[[:space:]]*([&!][^[:space:]]*[[:space:]]+)*[\"']?uses[\"']?[[:space:]]*(:|\$)"
COMMENT_RE='^[[:space:]]*#'
# A workflow line (not a comment) that sets or mentions what steers this check
# or its interpreter fails: a workflow cannot weaken its own pin check.
STEER_RE='VERIFY_ACTION_PINS_|RUBYOPT|RUBYLIB|GEM_PATH|GEM_HOME'
# A key whose value is a block scalar (`run: |`, `run: >-`, ...): the lines
# indented deeper than the key are text, not keys. A misread here cannot hide
# a key: the YAML cross-check below sees every `uses` value.
BLOCK_RE='^[[:space:]]*(-[[:space:]]+)*[^#[:space:]][^#]*:[[:space:]]+[|>][-+0-9]*[[:space:]]*(#.*)?$'

status=0
pins=""       # "<owner>/<repo> <sha> <tag> <action as written>", one per line
accepted=""   # "<file index>\t<accepted pin without its comment>", one per line
files=0
file_list=()
while IFS= read -r -d '' file; do
    files=$((files + 1))
    file_list+=("$file")
    lineno=0
    block_col=-1
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        if [[ "$line" =~ $STEER_RE ]] && ! [[ "$line" =~ $COMMENT_RE ]]; then
            echo "FAIL  $(basename "$file"):$lineno: sets or mentions VERIFY_ACTION_PINS_, RUBYOPT, RUBYLIB, GEM_PATH or GEM_HOME, which steer the pin check" >&2
            status=1
        fi
        if (( block_col >= 0 )); then
            lead="${line%%[![:space:]]*}"
            if [[ "$lead" == "$line" ]] || (( ${#lead} > block_col )); then
                continue                                # block scalar text
            fi
            block_col=-1
        fi
        if [[ "$line" =~ $BLOCK_RE ]]; then
            prefix="${line%%[!\ -]*}"
            block_col=${#prefix}
        fi
        if ! [[ "$line" =~ $USES_RE ]]; then
            if ! [[ "$line" =~ $COMMENT_RE ]] && [[ "$line" =~ $UNREAD_KEY_RE ]]; then
                echo "FAIL  $(basename "$file"):$lineno: a uses key not written as \`uses:\` or \`- uses:\`" >&2
                status=1
            fi
            continue
        fi
        value="${BASH_REMATCH[2]}"
        value="${value#"${value%%[![:space:]]*}"}"     # trim leading blanks
        value="${value%"${value##*[![:space:]]}"}"     # trim trailing blanks
        if [[ "$value" =~ $LOCAL_RE ]]; then
            continue                                    # local workflow or action
        fi
        if [[ "$value" =~ $PIN_RE ]]; then
            repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
            sha="${BASH_REMATCH[4]}"
            tag="${BASH_REMATCH[5]}"
            pins+="$repo $sha $tag ${value%%[[:space:]]*}"$'\n'
            accepted+="$((files - 1))"$'\t'"${value%%[[:space:]]*}"$'\n'
        else
            echo "FAIL  $(basename "$file"):$lineno: uses: $value is not <owner>/<repo>@<40-hex SHA> # vX.Y.Z" >&2
            status=1
        fi
    done < "$file"
done < <(find "$DIR" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z)

if (( files == 0 )); then
    echo "ERROR: no workflow file (*.yml, *.yaml) in $DIR" >&2
    exit 1
fi

# YAML cross-check (the program's header says what it refuses). Byte-identical
# in the six TrustPin repositories. It runs with --disable-gems and without
# RUBYOPT, RUBYLIB, GEM_PATH and GEM_HOME, so nothing outside the interpreter's
# own library steers it; it passes only on exit 0 and its exact report line
# with the number of files given, so a stand-in that prints nothing passes nothing.
read -r -d '' XCHECK_RB <<'RUBY' || true
# The same program in the six TrustPin repositories (Swift, Kotlin, Flutter, React Native SDKs,
# CLI, API, console); keep them byte-identical. Psych 3.1 (the macOS system Ruby 2.6) and later.
# Run as `ruby --disable-gems -e`, RUBYOPT, RUBYLIB, GEM_PATH and GEM_HOME unset.
# ARGV: the files. stdin: "<index>\t<value>" per external uses value the line check accepted.
# Prints one "YAML cross-check: <file>: <finding>" line per finding and exits 1 on any; else
# prints exactly "YAML cross-check: ok <number of files>", which the caller requires.
require "yaml"
accepted = Hash.new { |h, k| h[k] = {} }
STDIN.read.split("\n").each do |l|
  i, v = l.split("\t", 2)
  accepted[Integer(i)][v] = true
end
LOCAL = %r{\A\./[A-Za-z0-9_./-]+\z}
# Escapes only: ruby reads -e in the locale encoding, which may not be UTF-8 (LC_ALL=C, env -i).
BREAKS = /[\r\u0085\u2028\u2029]/
# Names that steer this check or its interpreter: no workflow may set or mention them.
STEERING = /VERIFY_ACTION_PINS_|RUBYOPT|RUBYLIB|GEM_PATH|GEM_HOME/
# At most this many nodes once aliases are expanded: an alias bomb is refused from the parse
# tree, before it is loaded, hashed as a key or printed.
MAX_NODES = 100_000
# A key GitHub may read as `uses`, in any letter case (folded, and upper-cased).
uses_key = lambda do |k|
  next false unless k.is_a?(String)
  s = k.dup.force_encoding(Encoding::UTF_8)
  next false unless s.valid_encoding?
  s.downcase(:fold) == "uses" || s.upcase == "USES" || s.downcase == "uses"
end
bad = 0
ARGV.each_with_index do |file, i|
  report = lambda { |msg| puts "YAML cross-check: #{file}: #{msg}"; bad += 1 }
  begin
    src = File.binread(file).force_encoding(Encoding::UTF_8)
    if !src.valid_encoding?
      report.call("not valid UTF-8"); next
    elsif src.include?("\0")
      report.call("holds a NUL character"); next
    elsif src.match?(BREAKS)
      report.call("holds a CR, NEL (U+0085), LS (U+2028) or PS (U+2029) character: a line break to YAML, not to a line reader"); next
    end
    stream = Psych.parse_stream(src, filename: file)
    docs = stream.children.size
    if docs != 1
      report.call("#{docs} YAML documents; a workflow is exactly one"); next
    end
    # Linear: an alias counts as the size of the latest node with its anchor, computed once.
    sizes = {}
    size = lambda do |n|
      next sizes.fetch(n.anchor, 1) if n.is_a?(Psych::Nodes::Alias)
      s = 1 + n.children.to_a.sum { |c| size.call(c) }
      sizes[n.anchor] = s if n.respond_to?(:anchor) && n.anchor
      s
    end
    if (count = size.call(stream)) > MAX_NODES
      report.call("#{count} nodes once aliases are expanded, more than #{MAX_NODES}"); next
    end
    # The document as written. Every node once, aliases not followed.
    nodes = []
    pending = [stream]
    until pending.empty?
      n = pending.pop
      nodes << n
      pending.concat(n.children.to_a)
    end
    nodes.each do |n|
      next unless n.is_a?(Psych::Nodes::Scalar) && (name = n.value[STEERING])
      report.call("names #{name}, which steers the pin check; a workflow never sets or mentions it")
    end
    # A duplicate key, or a merged (`<<`) key that an explicit or earlier key overrides, holds a
    # `uses` value the loaded tree drops: at most one `uses` key per mapping, merged keys counted.
    # An alias stands for every node that ever had its anchor (a redefinition included). Each
    # mapping and each anchor is counted once (memoised), so the count is linear.
    anchors = Hash.new { |h, k| h[k] = [] }
    nodes.each { |n| anchors[n.anchor] << n if !n.is_a?(Psych::Nodes::Alias) && n.respond_to?(:anchor) && n.anchor }
    targets = lambda { |n| n.is_a?(Psych::Nodes::Alias) ? anchors.fetch(n.anchor, []) : [n] }
    kinds = {}
    kind = lambda do |n|  # [a uses key?, a merge key?]
      own = lambda { |c| c.is_a?(Psych::Nodes::Scalar) ? [uses_key.call(c.value), c.value == "<<"] : [false, false] }
      next own.call(n) unless n.is_a?(Psych::Nodes::Alias)
      kinds[n.anchor] ||= begin
        all = targets.call(n).map { |c| own.call(c) }
        [all.any?(&:first), all.any?(&:last)]
      end
    end
    counts = {}.compare_by_identity
    by_anchor = {}
    count_keys = nil
    mapping_keys = lambda do |n|  # a mapping, or an alias of mappings
      next count_keys.call(n) if n.is_a?(Psych::Nodes::Mapping)
      next 0 unless n.is_a?(Psych::Nodes::Alias)
      by_anchor[[:map, n.anchor]] ||= anchors.fetch(n.anchor, []).grep(Psych::Nodes::Mapping).sum { |m| count_keys.call(m) }
    end
    merged_keys = lambda do |v|  # the value of a `<<` key: a mapping, a sequence of them, an alias
      sum = lambda { |c| c.is_a?(Psych::Nodes::Sequence) ? c.children.sum { |e| mapping_keys.call(e) } : mapping_keys.call(c) }
      next sum.call(v) unless v.is_a?(Psych::Nodes::Alias)
      by_anchor[[:merge, v.anchor]] ||= anchors.fetch(v.anchor, []).sum { |c| sum.call(c) }
    end
    count_keys = lambda do |map|
      next counts[map] if counts.key?(map)
      counts[map] = 0
      total = 0
      map.children.each_slice(2) do |k, v|
        is_uses, is_merge = kind.call(k)
        if is_uses
          total += 1
        elsif is_merge
          total += merged_keys.call(v)
        end
      end
      counts[map] = total
    end
    nodes.grep(Psych::Nodes::Mapping).each do |map|
      keys = count_keys.call(map)
      report.call("#{keys} uses keys in one mapping (duplicate or merged); at most one is allowed") if keys > 1
    end
    tree = Psych.safe_load(src, permitted_classes: [], permitted_symbols: [], aliases: true, filename: file)
  rescue Exception => e
    report.call("not readable as YAML: #{e.class}: #{e.message.lines.first.to_s.strip}"); next
  end
  seen = {}.compare_by_identity
  found = {}
  walk = lambda do |node, path|
    case node
    when Hash
      next if seen.key?(node)
      seen[node] = true
      node.each do |k, v|
        here = "#{path}.#{k.is_a?(String) ? k : k.inspect}"
        if uses_key.call(k)
          if !v.is_a?(String)
            report.call("#{here}: a uses value that is not a string: #{v.inspect}")
          elsif v.match?(LOCAL)
            # a local workflow or action
          elsif accepted[i].key?(v)
            found[v] = true
          else
            report.call("#{here}: YAML reads a uses value the line check did not accept: #{v.inspect}")
          end
        end
        walk.call(k, "#{here}<key>") if k.is_a?(Hash) || k.is_a?(Array)
        walk.call(v, here)
      end
    when Array
      next if seen.key?(node)
      seen[node] = true
      node.each_with_index { |e, j| walk.call(e, "#{path}[#{j}]") }
    end
  end
  begin
    walk.call(tree, "")
  rescue Exception => e
    report.call("could not be walked: #{e.class}"); next
  end
  (accepted[i].keys - found.keys).each do |v|
    report.call("the line check read a uses value YAML does not read as one: #{v.inspect}")
  end
end
exit 1 if bad > 0
puts "YAML cross-check: ok #{ARGV.size}"
RUBY
ruby_out=""
ruby_code=0
ruby_out="$(printf '%s' "$accepted" | env -u RUBYOPT -u RUBYLIB -u GEM_PATH -u GEM_HOME "$RUBY" --disable-gems -e "$XCHECK_RB" -- "${file_list[@]}" 2>&1)" || ruby_code=$?
if (( ruby_code != 0 )) || [[ "$ruby_out" != "YAML cross-check: ok ${#file_list[@]}" ]]; then
    [[ -n "$ruby_out" ]] && printf '%s\n' "$ruby_out" | sed 's/^/FAIL  /' >&2
    echo "FAIL  YAML cross-check failed (exit $ruby_code)" >&2
    status=1
fi

npins=$(printf '%s' "$pins" | sort -u -k1,3 | grep -c . || true)
if (( OFFLINE )); then
    if (( status != 0 )); then
        echo "❌ action pin guard failed: pin every external action as <owner>/<repo>@<40-hex SHA> # vX.Y.Z (see this script's header)" >&2
        exit 1
    fi
    echo "✅ $npins pin(s) in the required form; every other uses is local; YAML agrees (offline, no lookup)"
    exit 0
fi

# Runs a command with a watchdog; stdout in $out, stderr in $err. Returns the
# command's exit code, or non-zero when the watchdog stopped it.
limited() {  # limited <cmd...>
    local pid watchdog code=0
    "$@" > "$out" 2> "$err" &
    pid=$!
    (
        sleep "$TIMEOUT" & sleeper=$!
        trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
        wait "$sleeper"
        echo "timed out after ${TIMEOUT}s" >> "$err"
        kill -TERM "$pid" 2>/dev/null
    ) &
    watchdog=$!
    wait "$pid" || code=$?
    kill -TERM "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    return "$code"
}

api_get() {  # api_get <url>; JSON in $out
    local args=(-fsS --proto '=https' --max-time "$TIMEOUT" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")
    [[ -n "${GH_TOKEN:-}" ]] && args+=(-H "@$hdr")
    limited "${CURL[@]}" "${args[@]}" "$1"
}

out="$(mktemp)"
err="$(mktemp)"
hdr="$(mktemp)"
trap 'rm -f "$out" "$err" "$hdr"' EXIT
if [[ -n "${GH_TOKEN:-}" ]]; then
    chmod 600 "$hdr"
    printf 'Authorization: Bearer %s\n' "$GH_TOKEN" > "$hdr"
fi
HEX_RE='^[0-9a-f]{40}$'

verified=0
while read -r repo sha tag action; do
    [[ -n "$repo" ]] || continue
    name="$action # $tag"
    ok=1

    # Source 1: git ls-remote with peeling.
    code=0
    limited "${LOOKUP[@]}" "https://github.com/$repo" "refs/tags/$tag" "refs/tags/$tag^{}" || code=$?
    if (( code != 0 )); then
        echo "FAIL  $name: git ls-remote: lookup failed on https://github.com/$repo (exit $code): $(tr '\n' ' ' < "$err")" >&2
        ok=0
    else
        direct="" peeled=""
        while IFS=$'\t' read -r commit ref; do
            [[ "$ref" == "refs/tags/$tag" ]] && direct="$commit"
            [[ "$ref" == "refs/tags/$tag^{}" ]] && peeled="$commit"
        done < "$out"
        git_commit="${peeled:-$direct}"
        if [[ -z "$git_commit" ]]; then
            echo "FAIL  $name: git ls-remote: tag $tag not found on https://github.com/$repo" >&2
            ok=0
        elif ! [[ "$git_commit" =~ $HEX_RE ]]; then
            echo "FAIL  $name: git ls-remote: unexpected answer for tag $tag: $git_commit" >&2
            ok=0
        elif [[ "$git_commit" != "$sha" ]]; then
            echo "FAIL  $name: git ls-remote: tag $tag is commit $git_commit on https://github.com/$repo, not the pinned SHA" >&2
            ok=0
        fi
    fi

    # Source 2: the GitHub REST API, following annotated tag objects.
    url="$API/$repo/git/ref/tags/$tag"
    filter='if type == "object" and .ref == $ref and (.object.type | type) == "string" and (.object.sha | type) == "string" then "\(.object.type) \(.object.sha)" else error("unexpected") end'
    ref_name="refs/tags/$tag"
    api_commit=""
    hops=0
    while :; do
        code=0
        api_get "$url" || code=$?
        if (( code != 0 )); then
            echo "FAIL  $name: GitHub API: lookup failed on $url (exit $code): $(tr '\n' ' ' < "$err")" >&2
            ok=0; break
        fi
        if ! answer="$(jq -er --arg ref "$ref_name" "$filter" < "$out" 2> /dev/null)"; then
            echo "FAIL  $name: GitHub API: unexpected answer from $url" >&2
            ok=0; break
        fi
        otype="${answer%% *}" osha="${answer#* }"
        if ! [[ "$osha" =~ $HEX_RE ]]; then
            echo "FAIL  $name: GitHub API: unexpected answer from $url" >&2
            ok=0; break
        fi
        if [[ "$otype" == "commit" ]]; then
            api_commit="$osha"; break
        elif [[ "$otype" == "tag" ]] && (( hops < 5 )); then
            hops=$((hops + 1))
            url="$API/$repo/git/tags/$osha"
            # A tag object: no .ref; check it is the object asked for.
            filter='if type == "object" and .sha == $ref and (.object.type | type) == "string" and (.object.sha | type) == "string" then "\(.object.type) \(.object.sha)" else error("unexpected") end'
            ref_name="$osha"
        else
            echo "FAIL  $name: GitHub API: tag $tag does not resolve to a commit (object type $otype)" >&2
            ok=0; break
        fi
    done
    if [[ -n "$api_commit" && "$api_commit" != "$sha" ]]; then
        echo "FAIL  $name: GitHub API: tag $tag is commit $api_commit on $repo, not the pinned SHA" >&2
        ok=0
    fi

    if (( ok )); then
        echo "ok    $name ($([[ -n "$peeled" ]] && echo annotated || echo lightweight) tag; git ls-remote and GitHub API agree)"
        verified=$((verified + 1))
    else
        status=1
    fi
done < <(printf '%s' "$pins" | sort -u -k1,3)

if (( status != 0 )); then
    echo "❌ action pin verification failed; re-pin by the procedure in this script's header, never skip" >&2
    exit 1
fi
echo "✅ verified $verified pin(s) against their tags on the official repositories (git ls-remote and GitHub API agree)"
