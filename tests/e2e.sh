#!/bin/bash
# End to end with the real, patched Repowise (no container): sync.sh clones fixture repos (local git behind
# https:// names), indexes them, picks up a new commit and a new repo; nothing but `.repowise/` may appear in
# the clones, nothing agent-facing in HOME; then `serve` from the workspace lists both repos and answers the UI.
#
#   REPOWISE_BIN=<venv>/bin REPOWISE_WEB=<dir> bash tests/e2e.sh
#     REPOWISE_BIN: a venv with requirements.txt installed and the patch run
#     REPOWISE_WEB: the UI bundle (repowise-web.tar.gz, checked against the Containerfile's sha256) extracted
#
# Minutes per index. Needs no network: fixture repos only, telemetry off.
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
BIN="${REPOWISE_BIN:?set REPOWISE_BIN to the bin/ of a venv holding the patched Repowise}"
WEB="${REPOWISE_WEB:?set REPOWISE_WEB to the extracted UI bundle}"
WORK=$(mktemp -d)
SERVE_PID=
cleanup() {
  [ -n "$SERVE_PID" ] && kill -- "-$SERVE_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | tail -20 | sed 's/^/      /'; }
check() { local name="$1" out; shift; if out=$("$@" 2>&1); then ok "$name"; else bad "$name" "$out"; fi; }

export HOME="$WORK/home" PATH="$BIN:$PATH" REPOWISE="$BIN/repowise"
export REPOWISE_POD_NO_VECTORS=1 REPOWISE_TELEMETRY_DISABLED=1 DO_NOT_TRACK=1 REPOWISE_OFFLINE=1 REPOWISE_NO_OPEN=1
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$WORK/opt"
# The UI the way the image has it, seeded into HOME by run.sh's own function.
cp -a "$WEB" "$WORK/opt/web" && echo 0.62.0 > "$WORK/opt/web/.version"
POD_OPT="$WORK/opt" POD_RUN_SOURCED=1 bash -c ". '$HERE/pod/run.sh'; seed_ui" 2>/dev/null
git config --global url."file://$WORK/remotes/".insteadOf "https://git.test/"
git config --global user.name test && git config --global user.email test@example.invalid
git config --global init.defaultBranch main

fixture() { # fixture NAME: a small Python package with two commits
  local d="$WORK/remotes/$1"
  mkdir -p "$d/src/$1" "$d/tests"
  git init -q "$d"
  printf '"""%s."""\n\ndef parse(text):\n    return [w for w in text.split() if w]\n' "$1" > "$d/src/$1/core.py"
  printf 'from .core import parse\n\n\ndef main(argv):\n    return len(parse(" ".join(argv)))\n' > "$d/src/$1/cli.py"
  printf 'from %s.core import parse\n\n\ndef test_parse():\n    assert parse("a b") == ["a", "b"]\n' "$1" > "$d/tests/test_core.py"
  # shellcheck disable=SC2016  # the backticks are Markdown
  printf '# %s\n\nSee `src/%s/core.py`.\n' "$1" "$1" > "$d/README.md"
  git -C "$d" add -A && git -C "$d" commit -q -m "first"
  printf '\ndef count(text):\n    return len(parse(text))\n' >> "$d/src/$1/core.py"
  git -C "$d" commit -q -am "count"
}
fixture alpha; fixture beta
sync() { POD_DATA="$WORK/data" POD_REPOS="$1" bash "$HERE/pod/sync.sh" > "$WORK/sync.log" 2>&1; }
WS="$WORK/data/workspace"
only_repowise() { # only_repowise DIR: git sees nothing new in the clone but .repowise/
  local s; s=$(git -C "$1" status --porcelain --untracked-files=all | grep -v '^?? .repowise/' || true)
  [ -z "$s" ] || { echo "$s"; return 1; }
}
agent_files() { # nothing an agent would load, in the clones or in HOME
  local found
  found=$(cd "$WORK" && find data home \( -name CLAUDE.md -o -name AGENTS.md -o -name .claude -o -name .codex \
          -o -name .mcp.json -o -name .cursor -o -name .vscode \) -print 2>/dev/null)
  [ -z "$found" ] || { echo "$found"; return 1; }
}

if sync "https://git.test/alpha"; then ok "e2e: the first sync indexes"; else bad "e2e: the first sync indexes" "$(cat "$WORK/sync.log")"; fi
check "e2e: a workspace file and an index exist" test -f "$WS/.repowise-workspace.yaml" -a -f "$WS/alpha/.repowise/wiki.db"
check "e2e: no vector store was made" test ! -e "$WS/alpha/.repowise/lancedb"
check "e2e: init left the clone's files alone" only_repowise "$WS/alpha"
check "e2e: nothing agent-facing was written" agent_files

printf '\ndef total(texts):\n    return sum(count(t) for t in texts)\n' >> "$WORK/remotes/alpha/src/alpha/core.py"
git -C "$WORK/remotes/alpha" commit -q -am "total"
if sync "https://git.test/alpha,https://git.test/beta"; then ok "e2e: a sync with a new commit and a new repo"
else bad "e2e: a sync with a new commit and a new repo" "$(cat "$WORK/sync.log")"; fi
check "e2e: the new commit is checked out" \
  test "$(git -C "$WS/alpha" rev-parse HEAD)" = "$(git -C "$WORK/remotes/alpha" rev-parse HEAD)"
check "e2e: the new repo joined the workspace" grep -qE '^- path: beta$' "$WS/.repowise-workspace.yaml"
check "e2e: the new repo was indexed" test -f "$WS/beta/.repowise/wiki.db"
check "e2e: workspace add and update left the clones' files alone" \
  bash -c "$(declare -f only_repowise); only_repowise '$WS/alpha' && only_repowise '$WS/beta'"
check "e2e: still nothing agent-facing" agent_files
check "e2e: the index is at the new commit" grep -q "$(git -C "$WS/alpha" rev-parse HEAD)" "$WS/.repowise-workspace.yaml"

# serve from the workspace, as run.sh does (without socat: the UI port is reached directly)
API=$((20000 + RANDOM % 20000)); UI=$((API + 1))
(cd "$WS" && setsid repowise serve --no-open --host 127.0.0.1 --port "$API" --ui-port "$UI" > "$WORK/serve.log" 2>&1) &
SERVE_PID=$!
for _ in $(seq 1 90); do
  curl -sf "http://127.0.0.1:$API/health" >/dev/null 2>&1 && curl -sf "http://127.0.0.1:$UI/" >/dev/null 2>&1 && break
  sleep 2
done
check "e2e: the API answers" curl -sf "http://127.0.0.1:$API/health"
check "e2e: the API lists both repos" bash -c \
  "curl -sf http://127.0.0.1:$API/api/repos | python3 -c 'import json,sys; n={r[\"name\"] for r in json.load(sys.stdin)}; sys.exit(0 if {\"alpha\",\"beta\"} <= n else n)'"
check "e2e: the UI answers" curl -sf -o /dev/null "http://127.0.0.1:$UI/"
check "e2e: the UI forwards API calls itself" curl -sf -o /dev/null "http://127.0.0.1:$UI/api/repos"
check "e2e: serve downloaded no UI" bash -c "! grep -q 'Downloading web UI' '$WORK/serve.log'"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
