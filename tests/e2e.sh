#!/bin/bash
# End to end with the real, patched Repowise (no container): sync.sh clones fixture repos (local git behind
# https:// names), indexes them, picks up a new commit and a new repo, re-adds a half-added one; nothing but
# `.repowise/` may appear in the clones, nothing agent-facing in HOME; then `serve` from the workspace lists both repos and answers the UI.
#
#   REPOWISE_BIN=<venv>/bin REPOWISE_WEB=<dir> bash tests/e2e.sh
#     REPOWISE_BIN: a venv with requirements.txt installed and the patch run
#     REPOWISE_WEB: the UI bundle (repowise-web.tar.gz, checked against the Containerfile's sha256) extracted
#
# Minutes per index. Needs no network: fixture repos only, telemetry off. Exit 0 when every check passes, else 1.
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
export REPOWISE_POD_NO_VECTORS=1 REPOWISE_TELEMETRY_DISABLED=1 DO_NOT_TRACK=1 REPOWISE_OFFLINE=1 REPOWISE_NO_OPEN=1 \
       LITELLM_OFFLINE_MODE=true LITELLM_LOCAL_MODEL_COST_MAP=True NEXT_TELEMETRY_DISABLED=1 \
       HF_HUB_DISABLE_TELEMETRY=1 HF_HUB_OFFLINE=1
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$WORK/opt"
# The UI the way the image has it, seeded into HOME by run.sh's own function.
VERSION=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$HERE/pod/patch_repowise.py")
cp -a "$WEB" "$WORK/opt/web" && echo "$VERSION" > "$WORK/opt/web/.version"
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
only_repowise() { # only_repowise DIR: git sees nothing new in the clone but .repowise/, ignored files included
  # (Repowise lists the files it writes in .git/info/exclude, which hides them from a plain status).
  local s; s=$(git -C "$1" status --porcelain --untracked-files=all --ignored | grep -vE '^(\?\?|!!) \.repowise/' || true)
  [ -z "$s" ] || { echo "$s"; return 1; }
}
agent_files() { # nothing an agent would load, in the clones or in HOME (the files Repowise's agent targets write)
  local found
  found=$(cd "$WORK" && find data home \( -name CLAUDE.md -o -name AGENTS.md -o -name .claude -o -name .claude.json \
          -o -name .codex -o -name .mcp.json -o -name .cursor -o -name .vscode -o -name .kiro \
          -o -name copilot-instructions.md -o -name opencode.json -o -name opencode.jsonc -o -name opencode \
          -o -name .hermes -o -name .codeium \) -print 2>/dev/null)
  [ -z "$found" ] || { echo "$found"; return 1; }
}

round() { # round NAME URLS: one sync, reported
  if sync "$2"; then ok "e2e: $1"; else bad "e2e: $1" "$(cat "$WORK/sync.log")"; fi
}
commit_alpha() {
  printf '\ndef f%s(texts):\n    return sum(count(t) for t in texts)\n' "$1" >> "$WORK/remotes/alpha/src/alpha/core.py"
  git -C "$WORK/remotes/alpha" commit -q -am "f$1"
}
at_head() { # at_head FILE: the file records alpha's checked-out commit
  grep -q "$(git -C "$WS/alpha" rev-parse HEAD)" "$1"
}
both_clean() { only_repowise "$WS/alpha" && only_repowise "$WS/beta" && { [ ! -d "$WS/gamma" ] || only_repowise "$WS/gamma"; }; }

# 1. One repo: Repowise indexes it in place, with no workspace file.
round "one repo is indexed" "https://git.test/alpha"
check "e2e: its index is in the clone, with no workspace file" \
  test -f "$WS/alpha/.repowise/wiki.db" -a ! -f "$WS/.repowise-workspace.yaml"
check "e2e: no vector store was made" test ! -e "$WS/alpha/.repowise/lancedb"
check "e2e: init left the clone's files alone" only_repowise "$WS/alpha"
check "e2e: nothing agent-facing was written" agent_files
# 2. A new commit: updated in place.
commit_alpha 2
round "one repo with a new commit is updated" "https://git.test/alpha"
check "e2e: the new commit is checked out" \
  test "$(git -C "$WS/alpha" rev-parse HEAD)" = "$(git -C "$WORK/remotes/alpha" rev-parse HEAD)"
check "e2e: the in-place index is at the new commit" at_head "$WS/alpha/.repowise/state.json"
check "e2e: update left the clone's files alone" only_repowise "$WS/alpha"
check "e2e: update wrote nothing agent-facing" agent_files
# 3. A second repo: the next init builds the workspace.
round "a second repo makes a workspace" "https://git.test/alpha,https://git.test/beta"
check "e2e: both repos are in the workspace" \
  bash -c "grep -qE '^- path: alpha$' '$WS/.repowise-workspace.yaml' && grep -qE '^- path: beta$' '$WS/.repowise-workspace.yaml'"
check "e2e: the second repo was indexed" test -f "$WS/beta/.repowise/wiki.db"
check "e2e: workspace init left the clones' files alone" both_clean
check "e2e: and wrote nothing agent-facing" agent_files
# 4. A third repo and a new commit: workspace add, then update --workspace.
fixture gamma
commit_alpha 4
round "a third repo and a new commit" "https://git.test/alpha,https://git.test/beta,https://git.test/gamma"
check "e2e: the third repo joined the workspace" grep -qE '^- path: gamma$' "$WS/.repowise-workspace.yaml"
check "e2e: the third repo was indexed" test -f "$WS/gamma/.repowise/wiki.db"
check "e2e: the workspace index is at the new commit" at_head "$WS/.repowise-workspace.yaml"
check "e2e: workspace add and update left the clones' files alone" both_clean
check "e2e: still nothing agent-facing" agent_files
check "e2e: a normal round re-adds nothing" bash -c "! grep -q 'taking .* out of the workspace' '$WORK/sync.log'"
# 5. A repo listed in the workspace whose index never finished (the pod stopped mid-add): removed and added again.
rm "$WS/gamma/.repowise/state.json"
round "a half-added repo is added again" "https://git.test/alpha,https://git.test/beta,https://git.test/gamma"
check "e2e: it was taken out and added back" bash -c \
  "grep -q 'taking gamma out of the workspace' '$WORK/sync.log' && grep -q 'adding gamma to the workspace' '$WORK/sync.log'"
check "e2e: it is indexed again" grep -q '"last_sync_commit"' "$WS/gamma/.repowise/state.json"
check "e2e: and listed once" test "$(grep -cE '^- path: gamma$' "$WS/.repowise-workspace.yaml")" = 1
check "e2e: the re-add left the clones' files alone" both_clean

# serve from the workspace, as run.sh does: the UI port is reached directly, then through the host guard
API=$((20000 + RANDOM % 20000)); UI=$((API + 1))
(cd "$WS" && setsid repowise serve --no-open --host 127.0.0.1 --port "$API" --ui-port "$UI" > "$WORK/serve.log" 2>&1) &
SERVE_PID=$!
for _ in $(seq 1 90); do
  curl -sf "http://127.0.0.1:$API/health" >/dev/null 2>&1 && curl -sf "http://127.0.0.1:$UI/" >/dev/null 2>&1 && break
  sleep 2
done
check "e2e: the API answers" curl -sf "http://127.0.0.1:$API/health"
check "e2e: the API lists all three repos" bash -c \
  "curl -sf http://127.0.0.1:$API/api/repos | python3 -c 'import json,sys; n={r[\"name\"] for r in json.load(sys.stdin)}; sys.exit(0 if {\"alpha\",\"beta\",\"gamma\"} <= n else n)'"
check "e2e: the UI answers" curl -sf -o /dev/null "http://127.0.0.1:$UI/"
check "e2e: the UI forwards API calls itself" curl -sf -o /dev/null "http://127.0.0.1:$UI/api/repos"
GUARD=$((UI + 1))
python3 -I "$HERE/pod/hostguard.py" --listen "127.0.0.1:$GUARD" --upstream "127.0.0.1:$UI" &
GUARD_PID=$!
for _ in $(seq 1 50); do curl -sf -o /dev/null "http://127.0.0.1:$GUARD/" 2>/dev/null && break; sleep 0.2; done
check "e2e: the dashboard answers through the host guard" curl -sf -o /dev/null "http://127.0.0.1:$GUARD/"
check "e2e: and its API, forwarded by the UI" curl -sf -o /dev/null "http://127.0.0.1:$GUARD/api/repos"
check "e2e: a rebound Host is refused by the guard" \
  bash -c "test \"\$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: rebind.evil.example' http://127.0.0.1:$GUARD/api/repos)\" = 403"
check "e2e: a cross-origin request is refused by the guard" \
  bash -c "test \"\$(curl -s -o /dev/null -w '%{http_code}' -H 'Origin: https://evil.example' http://127.0.0.1:$GUARD/api/repos)\" = 403"
kill "$GUARD_PID" 2>/dev/null
check "e2e: serve downloaded no UI" bash -c "! grep -q 'Downloading web UI' '$WORK/serve.log'"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
