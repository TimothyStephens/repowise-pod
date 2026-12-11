#!/bin/bash
# Offline tests: the patch, the sync round (fake repowise, local git remotes behind https:// names), the UI
# seeding, the pins, and the compose file against agentbox's deploy contract when agentbox is next door.
#
#   bash tests/run.sh               all offline tests
#   REPOWISE_SITE=<site-packages> bash tests/run.sh
#                                   also patch a real Repowise 0.62.0 install (a scratch copy of it)
#
# AGENTBOX_DIR (default ../agentbox) locates agentbox for the compose check, which also needs PyYAML.
# Exit: 0 when green, 1 on any failure, 3 when nothing failed but a test could not run (reported as SKIP).
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PASS=0 FAIL=0 SKIP=0

ok()   { PASS=$((PASS + 1)); printf 'ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s (%s)\n' "$1" "$2"; }
check() { # check NAME COMMAND...: pass when the command succeeds
  local name="$1" out; shift
  if out=$("$@" 2>&1); then ok "$name"; else bad "$name" "$out"; fi
}
refuses() { # refuses NAME CODE COMMAND...: pass when the command exits with CODE
  local name="$1" code="$2" out rc; shift 2
  out=$("$@" 2>&1); rc=$?
  if [ "$rc" = "$code" ]; then ok "$name"; else bad "$name" "exit $rc, wanted $code: $out"; fi
}

# --- patch_repowise.py ---------------------------------------------------------------------------------
PATCH="$HERE/pod/patch_repowise.py"
fake_site() { # fake_site DIR VERSION: a site-packages holding only the lines the patch looks for
  mkdir -p "$1/repowise/cli/providers" "$1/repowise-$2.dist-info"
  python3 - "$1/repowise/cli/providers/vector_store.py" "$PATCH" <<'EOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("p", sys.argv[2]); p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)
open(sys.argv[1], "w").write("def build_vector_store(repo_path, embedder):\n" + p.OLD + "\n        return None\n")
EOF
}
fake_site "$WORK/site" 0.62.0
check "patch: applies to 0.62.0" python3 "$PATCH" "$WORK/site"
check "patch: the vector store is skipped only under REPOWISE_POD_NO_VECTORS=1" \
  grep -q 'os.environ.get("REPOWISE_POD_NO_VECTORS") == "1"' "$WORK/site/repowise/cli/providers/vector_store.py"
check "patch: a second run leaves it as it is" bash -c "python3 '$PATCH' '$WORK/site' | grep -q 'already patched'"
fake_site "$WORK/site-new" 0.63.0
refuses "patch: refuses another Repowise version" 1 python3 "$PATCH" "$WORK/site-new"
fake_site "$WORK/site-changed" 0.62.0
printf 'changed upstream\n' > "$WORK/site-changed/repowise/cli/providers/vector_store.py"
refuses "patch: refuses when the patched lines changed" 1 python3 "$PATCH" "$WORK/site-changed"
fake_site "$WORK/site-lance" 0.62.0
mkdir "$WORK/site-lance/lancedb"
refuses "patch: refuses an install with lancedb in it" 1 python3 "$PATCH" "$WORK/site-lance"
if [ -n "${REPOWISE_SITE:-}" ] && [ -f "$REPOWISE_SITE/repowise/cli/providers/vector_store.py" ]; then
  mkdir -p "$WORK/real/repowise/cli/providers"
  cp -r "$REPOWISE_SITE"/repowise-*.dist-info "$WORK/real/"
  cp "$REPOWISE_SITE/repowise/cli/providers/vector_store.py" "$WORK/real/repowise/cli/providers/"
  # The site may be patched already (the image's is): undo NEW, and prove the result is the file the wheel
  # installed by the sha256 in its RECORD, so the patch is tested against upstream, not against itself.
  check "patch: the real file, unpatched, is the one the 0.62.0 wheel installed" python3 - "$PATCH" "$WORK/real" <<'EOF'
import base64, glob, hashlib, importlib.util, os, sys
spec = importlib.util.spec_from_file_location("p", sys.argv[1]); p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)
path = os.path.join(sys.argv[2], p.TARGET)
text = open(path, encoding="utf-8").read().replace(p.NEW, p.OLD)
open(path, "w", encoding="utf-8").write(text)
record = open(glob.glob(os.path.join(sys.argv[2], "repowise-*.dist-info", "RECORD"))[0]).read().splitlines()
want = next(line.split(",")[1] for line in record if line.startswith(p.TARGET.replace(os.sep, "/") + ","))
have = "sha256=" + base64.urlsafe_b64encode(hashlib.sha256(text.encode()).digest()).rstrip(b"=").decode()
sys.exit(0 if have == want else f"{p.TARGET}: {have}, the wheel's RECORD says {want}")
EOF
  check "patch: applies to the real 0.62.0 file" bash -c "python3 '$PATCH' '$WORK/real' | grep -q '^patch_repowise: patched '"
  check "patch: the real file still compiles" python3 -m py_compile "$WORK/real/repowise/cli/providers/vector_store.py"
else
  skip "patch: the real 0.62.0 file" "set REPOWISE_SITE to a Repowise 0.62.0 site-packages"
fi

# --- sync.sh -------------------------------------------------------------------------------------------
# Remotes are local repos; git rewrites https://git.test/ to them (url.insteadOf), so sync.sh runs unchanged.
REMOTES="$WORK/remotes"
mkdir -p "$REMOTES" "$WORK/bin"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global url."file://$REMOTES/".insteadOf "https://git.test/"
git config --global user.name test && git config --global user.email test@example.invalid
git config --global init.defaultBranch main
new_remote() {
  git init -q "$REMOTES/$1" && git -C "$REMOTES/$1" commit -q --allow-empty -m "first $1"
}
# alpha.git is reached as .../alpha.git, beta and gamma without the suffix: the name drops it either way.
new_remote alpha.git; new_remote beta; new_remote gamma
# A fake repowise: records its arguments (and where it ran), and does what Repowise 0.62.0 does on the points
# sync.sh relies on: init over two or more repos writes the workspace file (with yaml.dump, which quotes names
# such as '2048'; alias = the lowercased name), over one it indexes that repo in place; a finished init or
# update records last_sync_commit in the repo's .repowise/state.json (only then is a repo indexed). A repo
# holding HEAVY is killed mid-index, as the kernel kills Repowise on a repo too big for memory: `workspace add`
# has listed it by then, and `update --workspace` dies on it.
cat > "$WORK/bin/repowise" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
printf '%s %s\n' "$(basename "$PWD")" "$1" >> "$FAKE_LOG.cwd"
indexed() { mkdir -p "$1/.repowise" && : > "$1/.repowise/wiki.db" && \
  printf '{"last_sync_commit": "%s"}\n' "$(git -C "$1" rev-parse HEAD)" > "$1/.repowise/state.json"; }
ws() { python3 -c 'import sys, yaml; exec(sys.argv[1])' "$@"; }
LOAD='d = yaml.safe_load(open(".repowise-workspace.yaml")); rs = d["repos"]'
SAVE='open(".repowise-workspace.yaml", "w").write(yaml.dump(d, sort_keys=False))'
if [ "$1" = init ]; then
  set -- */
  for d in "$@"; do indexed "${d%/}"; done
  if [ "$#" -gt 1 ]; then
    ws 'd = {"version": 1, "repos": [{"path": p, "alias": p.lower()} for p in sys.argv[2:]]}; '"$SAVE" "${@%/}"
  fi
elif [ "$1" = workspace ] && [ "$2" = add ]; then
  if ws "$LOAD"'; sys.exit(sys.argv[2].lower() in [r["alias"] for r in rs])' "$3"; then :; else
    echo "Error: Alias '${3,,}' already exists" >&2; exit 1; fi
  ws "$LOAD"'; rs.append({"path": sys.argv[2], "alias": sys.argv[2].lower()}); '"$SAVE" "$3"
  mkdir -p "$3/.repowise" && : > "$3/.repowise/wiki.db"
  [ -e "$3/HEAVY" ] && kill -9 $$
  indexed "$3"
elif [ "$1" = workspace ] && [ "$2" = remove ]; then
  ws "$LOAD"'; n = len(rs); rs[:] = [r for r in rs if r["alias"] != sys.argv[2]]; '"$SAVE"'; sys.exit(len(rs) == n)' "$3" \
    || { echo "Error: No repo with alias '$3' found" >&2; exit 1; }
elif [ "$1" = update ] && [ "$2" = --workspace ]; then
  for p in $(ws "$LOAD"'; print(" ".join(r["path"] for r in rs))'); do
    if [ -e "$p/HEAVY" ]; then kill -9 $$; fi
  done
fi
EOF
chmod +x "$WORK/bin/repowise"
export FAKE_LOG="$WORK/fake.log" REPOWISE="$WORK/bin/repowise"
sync() { POD_DATA="$WORK/data" POD_REPOS="$1" bash "$HERE/pod/sync.sh"; }
WS="$WORK/data/workspace"

# One repo: indexed in place, then updated in place.
check "sync: one repo is indexed" sync "https://git.test/alpha.git"
check "sync: one repo gets no workspace file" test ! -f "$WS/.repowise-workspace.yaml" -a -f "$WS/alpha/.repowise/wiki.db"
check "scripts: pod/run.sh and pod/sync.sh are committed executable (the image runs them directly)" \
  bash -c "test \"\$(git -C '$HERE' ls-files -s pod/run.sh pod/sync.sh | cut -c1-6 | sort -u)\" = 100755"
: > "$FAKE_LOG"; : > "$FAKE_LOG.cwd"
git -C "$REMOTES/alpha.git" commit -q --allow-empty -m "alpha again"
check "sync: a later round with one repo succeeds" sync "https://git.test/alpha.git"
check "sync: one repo is updated where it is, not initialised again" \
  test "$(cat "$FAKE_LOG.cwd")" = "alpha update"
serve_dir() { POD_DATA="$WORK/data" POD_RUN_SOURCED=1 bash -c ". '$HERE/pod/run.sh'; serve_dir"; }
check "run: with one repo, serve runs in its clone" test "$(serve_dir)" = "$WS/alpha"
# An index cut short (wiki.db but no finished sync) is not served and is redone by init, not updated.
rm "$WS/alpha/.repowise/state.json"
check "run: an unfinished index is not served" test "$(serve_dir)" = "$WS"
: > "$FAKE_LOG"; : > "$FAKE_LOG.cwd"
check "sync: an unfinished single-repo index is redone" sync "https://git.test/alpha.git"
check "sync: by init, not update" grep -q "^init . " "$FAKE_LOG"
check "sync: keeping the agent-off config" test -f "$WS/alpha/.repowise/config.yaml"
check "run: and the finished index is served again" test "$(serve_dir)" = "$WS/alpha"
# A second repo: the next init builds the workspace.
check "sync: the first round clones every repo" sync "https://git.test/alpha.git, https://git.test/beta"
check "sync: each clone gets a config with every agent-facing file off" \
  bash -c "grep -qx '  claude_md: false' '$WS/beta/.repowise/config.yaml' && grep -qx 'editor_setup: false' '$WS/beta/.repowise/config.yaml'"
check "sync: clones are named after the URL" test -d "$WS/alpha/.git" -a -d "$WS/beta/.git"
check "run: with a workspace, serve runs in the workspace" test "$(serve_dir)" = "$WS"
check "sync: the first index is one workspace init with no agent setup" \
  grep -qx "init . --yes --no-prose --all --no-claude-md --no-agents --no-codex --no-hook --no-distill-hook --no-editor-setup --no-save-key --no-onboarding" "$FAKE_LOG"
git -C "$REMOTES/alpha.git" commit -q --allow-empty -m "second alpha"
: > "$FAKE_LOG"
check "sync: a later round succeeds" sync "https://git.test/alpha.git,https://git.test/beta"
check "sync: a later round fast-forwards to the remote" \
  test "$(git -C "$WS/alpha" rev-parse HEAD)" = "$(git -C "$REMOTES/alpha.git" rev-parse HEAD)"
check "sync: Repowise's own files survive the reset" test -d "$WS/alpha/.repowise"
check "sync: a later round updates the workspace" grep -qx "update --workspace" "$FAKE_LOG"
check "sync: a later round does not init again" bash -c "! grep -q '^init' '$FAKE_LOG'"
: > "$FAKE_LOG"
check "sync: a repo added to POD_REPOS is cloned" sync "https://git.test/alpha.git,https://git.test/beta,https://git.test/gamma"
check "sync: and added to the workspace, saving no key" grep -qx "workspace add gamma --no-save-key" "$FAKE_LOG"
# A name yaml.dump quotes ('2048') is still found in the workspace file: no second `workspace add`.
new_remote 2048
check "sync: a repo whose name YAML quotes is added" sync "https://git.test/alpha.git,https://git.test/beta,https://git.test/gamma,https://git.test/2048"
: > "$FAKE_LOG"
check "sync: and the next round does not add it again" sync "https://git.test/alpha.git,https://git.test/beta,https://git.test/gamma,https://git.test/2048"
check "sync: but updates the workspace" bash -c "grep -qx 'update --workspace' '$FAKE_LOG' && ! grep -q 'workspace add' '$FAKE_LOG'"
git -C "$REMOTES/beta" commit -q --allow-empty -m "rewritten" --amend
check "sync: a force-pushed remote is followed" sync "https://git.test/alpha.git,https://git.test/beta,https://git.test/gamma"
check "sync: the clone now matches the rewritten remote" \
  test "$(git -C "$WS/beta" rev-parse HEAD)" = "$(git -C "$REMOTES/beta" rev-parse HEAD)"

before=$(ls "$WS")
for bad_url in "http://git.test/alpha.git" "ssh://git.test/alpha.git" "git@github.com:x/alpha.git" \
               "file:///etc" "https://user:secret@git.test/alpha.git" "https://git.test/alpha.git?x=1" \
               "https://git.test/" "https://git.test/../.."; do
  refuses "sync: refuses '$bad_url'" 2 sync "$bad_url"
done
refuses "sync: refuses a repo named packages (serve would build it)" 2 sync "https://git.test/packages.git"
# Repowise's workspace scan skips these names (core/workspace/scanner.py, _SCAN_SKIP_DIRS): never indexed.
for skipped in build dist target vendor coverage htmlcov venv node_modules site-packages; do
  refuses "sync: refuses a repo named $skipped (Repowise's scan skips it)" 2 sync "https://git.test/$skipped.git"
done
out=$(sync "https://x-access-token:ghp_secret123@git.test/alpha.git" 2>&1)
check "sync: a refused URL's credentials are not logged" \
  bash -c "grep -q 'refused:' <<<\"\$1\" && ! grep -q ghp_secret123 <<<\"\$1\"" _ "$out"
refuses "sync: refuses two URLs that clone into one name" 2 sync "https://git.test/alpha.git,https://other.test/alpha"
refuses "sync: refuses two names that differ only in case (Repowise lowercases aliases)" 2 sync "https://git.test/alpha.git,https://other.test/Alpha"
refuses "sync: refuses an empty POD_REPOS" 2 sync " , "
check "sync: a refused round touches nothing" test "$(ls "$WS")" = "$before"
git -C "$WS/gamma" remote set-url origin "https://git.test/alpha.git"
: > "$FAKE_LOG"
refuses "sync: a clone of another URL fails the round" 1 sync "https://git.test/alpha.git,https://git.test/gamma"
check "sync: and the other repos still sync and index" grep -qx "update --workspace" "$FAKE_LOG"

# A remote that tracks Repowise's own files is refused: Repowise would load its .repowise/.env into its
# environment (code execution) and follow its config. Neither a new clone nor a later fetch checks it out.
new_remote evil
mkdir -p "$REMOTES/evil/.repowise" && echo 'NODE_OPTIONS=--require=/tmp/x.js' > "$REMOTES/evil/.repowise/.env"
git -C "$REMOTES/evil" add -A && git -C "$REMOTES/evil" commit -q -m "tracks .repowise"
: > "$FAKE_LOG"
refuses "sync: a repo that tracks .repowise/ is refused" 1 sync "https://git.test/alpha.git,https://git.test/evil"
check "sync: and nothing of it is checked out" test ! -e "$WS/evil/.repowise/.env"
new_remote later
check "sync: a clean repo is cloned" sync "https://git.test/alpha.git,https://git.test/later"
good=$(git -C "$WS/later" rev-parse HEAD)
echo "version: 1" > "$REMOTES/later/.repowise-workspace.yaml"
git -C "$REMOTES/later" add -A && git -C "$REMOTES/later" commit -q -m "now tracks a workspace file"
refuses "sync: a remote that starts tracking Repowise files fails the round" 1 sync "https://git.test/alpha.git,https://git.test/later"
check "sync: and the clone stays where it was" test "$(git -C "$WS/later" rev-parse HEAD)" = "$good"
check "sync: with nothing new checked out" test ! -e "$WS/later/.repowise-workspace.yaml"
# A fetch that fails is a failed round, not a silent reset to the old commit.
mv "$REMOTES/beta" "$REMOTES/beta.gone"
out=$(sync "https://git.test/alpha.git,https://git.test/beta" 2>&1); rc=$?
mv "$REMOTES/beta.gone" "$REMOTES/beta"
check "sync: a failed fetch fails the round (exit 1)" test "$rc" = 1
check "sync: and names the repo" grep -q "failed: beta" <<<"$out"
# Clones that fail while there is no workspace yet: the round after a failed clone updates the one indexed
# repo in place (init would index the same single clone again).
rm -rf "$WORK/data"; : > "$FAKE_LOG"
check "sync: a lone repo is indexed" sync "https://git.test/alpha.git"
: > "$FAKE_LOG"; : > "$FAKE_LOG.cwd"
refuses "sync: a second repo that fails to clone fails the round" 1 sync "https://git.test/alpha.git,https://git.test/missing"
check "sync: and the cloned one is updated in place, not initialised again" test "$(cat "$FAKE_LOG.cwd")" = "alpha update"
# A clone the network cuts short (GitHub resets big packs) is tried once more before the repo fails.
# The fake git fails the first $FLAKY clones, leaving a partial directory as an interrupted clone can.
REAL_GIT=$(command -v git)
mkdir -p "$WORK/flakybin"
cat > "$WORK/flakybin/git" <<EOF
#!/bin/bash
if [ "\$1" = clone ] && [ "\$(wc -l < "\$FLAKY_COUNT")" -lt "\$FLAKY" ]; then
  echo x >> "\$FLAKY_COUNT"; mkdir -p "\${@: -1}/.git"; echo "fatal: early EOF" >&2; exit 128
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$WORK/flakybin/git"
flaky_sync() { # flaky_sync FAILURES POD_REPOS
  : > "$WORK/flaky.count"
  PATH="$WORK/flakybin:$PATH" FLAKY="$1" FLAKY_COUNT="$WORK/flaky.count" sync "$2"
}
rm -rf "$WORK/data"
check "sync: a clone cut short once is tried again and succeeds" flaky_sync 1 "https://git.test/alpha.git"
check "sync: and the retried clone is complete" git -C "$WS/alpha" rev-parse --verify -q HEAD
rm -rf "$WORK/data"
refuses "sync: a clone cut short twice fails the round" 1 flaky_sync 2 "https://git.test/alpha.git"
check "sync: and leaves no partial clone" test ! -e "$WS/alpha"

# --- sync.sh: POD_GITHUB_USER ---------------------------------------------------------------------------
# A fake curl answers the GitHub API from $FAKE_GH/<user>-<page>.json, and fails like curl -f on a 404
# (exit 22) when there is no such file. gh_page USER PAGE NAME[:fork|:archived|=URL]... writes one page.
mkdir -p "$WORK/ghbin" "$WORK/gh"
cat > "$WORK/ghbin/curl" <<'EOF2'
#!/bin/bash
url="${*: -1}"; printf '%s\n' "$url" >> "$FAKE_CURL_LOG"
[[ "$url" =~ ^https://api\.github\.com/users/([^/?]+)/repos\?.*[?\&]page=([0-9]+) ]] || exit 3
f="$FAKE_GH/${BASH_REMATCH[1]}-${BASH_REMATCH[2]}.json"
[ -f "$f" ] || exit 22
cat "$f"
EOF2
chmod +x "$WORK/ghbin/curl"
gh_page() {
  python3 - "$@" > "$WORK/gh/$1-$2.json" <<'EOF2'
import json, sys
out = []
for spec in sys.argv[3:]:
    spec, _, url = spec.partition("=")
    name, _, flag = spec.partition(":")
    out.append({"name": name, "clone_url": url or f"https://git.test/{name}",
                "fork": flag == "fork", "archived": flag == "archived", "disabled": False})
print(json.dumps(out))
EOF2
}
gh_sync() { # gh_sync POD_REPOS POD_GITHUB_USER [POD_GITHUB_SKIP]
  PATH="$WORK/ghbin:$PATH" FAKE_GH="$WORK/gh" FAKE_CURL_LOG="$WORK/curl.log" \
    POD_DATA="$WORK/data" POD_REPOS="$1" POD_GITHUB_USER="$2" POD_GITHUB_SKIP="${3:-}" bash "$HERE/pod/sync.sh"
}
new_remote delta; new_remote epsilon; git init -q "$REMOTES/hollow"
forks=(); for i in $(seq 1 97); do forks+=("fork$i:fork"); done
gh_page tim 1 "${forks[@]}" old:archived delta "alpha=https://other.test/alpha.git"
gh_page tim 2 epsilon .github packages alpha.git hollow
rm -rf "$WORK/data"; : > "$FAKE_LOG"; : > "$WORK/curl.log"
check "github: a round with POD_GITHUB_USER succeeds" gh_sync "https://git.test/alpha.git" tim
check "github: the user's repos are cloned beside POD_REPOS" test -d "$WS/alpha/.git" -a -d "$WS/delta/.git" -a -d "$WS/epsilon/.git"
check "github: forks and archived repos are left out" test ! -e "$WS/fork1" -a ! -e "$WS/old"
check "github: names the pod refuses are skipped, not cloned" test ! -e "$WS/.github" -a ! -e "$WS/packages"
check "github: a repo with no commits is skipped and leaves no clone" test ! -e "$WS/hollow"
check "github: the repo POD_REPOS already lists is cloned once" bash -c "shopt -s nocaseglob; set -- \"$WS\"/alpha*; test \$# = 1"
check "github: and stays a clone of the POD_REPOS URL" \
  test "$(git -C "$WS/alpha" config --get remote.origin.url)" = "https://git.test/alpha.git"
check "github: every page is read, and no more (a page of fewer than 100 is the last)" \
  test "$(grep -c 'api.github.com/users/tim/repos?type=owner&per_page=100&page=[12]$' "$WORK/curl.log")" = 2
check "github: one workspace init over the three clones" grep -q "^init . " "$FAKE_LOG"
new_remote zeta
gh_page tim 2 epsilon zeta
: > "$FAKE_LOG"
check "github: a repo the user creates later is picked up" gh_sync "https://git.test/alpha.git" tim
check "github: and added to the workspace" grep -qx "workspace add zeta --no-save-key" "$FAKE_LOG"
gh_page tim 1 "${forks[@]}" old:archived delta delta2:fork
check "github: POD_GITHUB_USER alone is enough" gh_sync "" tim
: > "$FAKE_LOG"
refuses "github: an API that cannot be read fails the round" 1 gh_sync "https://git.test/alpha.git" nobody
check "github: and the known repos still sync and index" grep -qx "update --workspace" "$FAKE_LOG"
check "sync: a clone is matched to its URL ignoring case and a .git suffix, as GitHub does" \
  gh_sync "https://GIT.test/alpha" ""
gh_page empty 1 only:fork
rm -rf "$WORK/data"; : > "$FAKE_LOG"
refuses "github: a user with nothing to sync fails the round" 1 gh_sync "" empty
check "github: and Repowise is not run over an empty folder" test ! -s "$FAKE_LOG"
refuses "github: refuses a POD_GITHUB_USER that is not a GitHub user name" 2 gh_sync "" "tim/../x"
refuses "sync: refuses an empty POD_REPOS and POD_GITHUB_USER" 2 gh_sync " , " ""

# POD_GITHUB_SKIP: the user's repos that are not synced; one already in the workspace is taken out of it.
new_remote kappa; new_remote heavy
echo "too big" > "$REMOTES/heavy/HEAVY"; git -C "$REMOTES/heavy" add -A && git -C "$REMOTES/heavy" commit -q -m big
gh_page kim 1 delta epsilon kappa
rm -rf "$WORK/data"; : > "$FAKE_LOG"
check "skip: a round of the user's repos" gh_sync "" kim
git -C "$REMOTES/kappa" commit -q --allow-empty -m "kappa again"
: > "$FAKE_LOG"
check "skip: a skipped repo (named in any case) is not synced" gh_sync "" kim "Kappa, nothing-such"
check "skip: and is taken out of the workspace" grep -qx "workspace remove kappa" "$FAKE_LOG"
check "skip: and is not fetched" bash -c "test \"\$(git -C '$WS/kappa' rev-parse HEAD)\" != \"\$(git -C '$REMOTES/kappa' rev-parse HEAD)\" && ! grep -q kappa '$WS/.repowise-workspace.yaml'"
: > "$FAKE_LOG"
check "skip: the next round leaves it alone" gh_sync "" kim kappa
check "skip: with no second removal" bash -c "! grep -q kappa '$FAKE_LOG'"
check "skip: POD_REPOS still syncs a repo the skip list names" gh_sync "https://git.test/kappa" kim kappa
check "skip: and keeps it in the workspace" grep -q kappa "$WS/.repowise-workspace.yaml"
# A repo whose index is killed (out of memory) is left out of the workspace, so the others still update.
gh_page kim 1 delta epsilon heavy
: > "$FAKE_LOG"
out=$(gh_sync "" kim 2>&1); rc=$?
check "killed: a repo whose index is killed fails the round (exit 1)" test "$rc" = 1
check "killed: and names it" grep -q "failed: adding heavy" <<<"$out"
check "killed: it is taken out of the workspace again" bash -c "! grep -q heavy '$WS/.repowise-workspace.yaml'"
check "killed: and the other repos still update" grep -qx "update --workspace" "$FAKE_LOG"
check "killed: and the update is not killed" bash -c "! grep -q 'Killed.*update --workspace' <<<\"\$1\"" _ "$out"
check "killed: once skipped, the round is clean" gh_sync "" kim heavy
# A repo a stopped or killed round left listed with no finished index is added again (the update alone would
# never index it).
git -C "$REMOTES/heavy" rm -q HEAVY && git -C "$REMOTES/heavy" commit -q -m smaller
python3 -c 'import yaml; p = "'"$WS"'/.repowise-workspace.yaml"; d = yaml.safe_load(open(p)); d["repos"].append({"path": "heavy", "alias": "heavy"}); open(p, "w").write(yaml.dump(d, sort_keys=False))'
rm -f "$WS/heavy/.repowise/state.json"
: > "$FAKE_LOG"
check "half-added: a round with a listed, unindexed repo succeeds" gh_sync "" kim
check "half-added: it is taken out of the workspace and added again" \
  bash -c "grep -qx 'workspace remove heavy' '$FAKE_LOG' && grep -qx 'workspace add heavy --no-save-key' '$FAKE_LOG'"
check "half-added: and is now indexed" grep -q last_sync_commit "$WS/heavy/.repowise/state.json"
check "half-added: and listed once" test "$(grep -c 'path: heavy' "$WS/.repowise-workspace.yaml")" = 1

# --- run.sh: seeding the UI ----------------------------------------------------------------------------
mkdir -p "$WORK/opt/web" && echo 0.62.0 > "$WORK/opt/web/.version" && echo "// ui" > "$WORK/opt/web/server.js"
seed() { HOME="$WORK/home" POD_OPT="$WORK/opt" POD_RUN_SOURCED=1 bash -c ". '$HERE/pod/run.sh'; seed_ui"; }
check "run: the UI is copied into HOME's cache" seed
check "run: with serve's version marker" test "$(cat "$WORK/home/.repowise/web/.version")" = 0.62.0
echo keep > "$WORK/home/.repowise/web/marker"
seed >/dev/null 2>&1
check "run: an up-to-date cache is left alone" test -f "$WORK/home/.repowise/web/marker"
echo 0.61.0 > "$WORK/home/.repowise/web/.version"
seed >/dev/null 2>&1
check "run: a cache of another version is replaced" test ! -f "$WORK/home/.repowise/web/marker"
# A copy cut short (here: a cp that copies server.js and .version, then fails) is not trusted next time.
echo "// chunk" > "$WORK/opt/web/chunk.js"
mkdir -p "$WORK/cutcp"
cat > "$WORK/cutcp/cp" <<'EOF2'
#!/bin/bash
dst="${*: -1}"; src="${*: -2:1}"
mkdir -p "$dst" && command -p cp "$src/server.js" "$src/.version" "$dst/"
exit 1
EOF2
chmod +x "$WORK/cutcp/cp"
rm -rf "$WORK/home/.repowise/web"
PATH="$WORK/cutcp:$PATH" seed >/dev/null 2>&1
seed >/dev/null 2>&1
check "run: a UI copy cut short is done again, not trusted" test -f "$WORK/home/.repowise/web/chunk.js"
refuses "run: refuses a POD_REFRESH_MINUTES that is not whole minutes" 2 \
  env POD_REFRESH_MINUTES=0.5 HOME="$WORK/home" POD_OPT="$WORK/opt" POD_DATA="$WORK/data" bash "$HERE/pod/run.sh"

# --- run.sh main: first-sync gate and the serve launch ---------------------------------------------------
# Fakes: sync.sh exits $FAKE_SYNC_RC; hostguard.py and `repowise serve` record their arguments (serve also its
# directory, after waiting for the guard's record); `sleep` fails, so the refresh loop ends at once.
MAIN="$WORK/main"
mkdir -p "$MAIN/opt/web" "$MAIN/bin"
cp "$WORK/opt/web/.version" "$WORK/opt/web/server.js" "$MAIN/opt/web/"
cat > "$MAIN/opt/sync.sh" <<'EOF2'
#!/bin/bash
exit "${FAKE_SYNC_RC:-0}"
EOF2
printf 'import sys\nopen(sys.argv[0] + ".args", "w").write(" ".join(sys.argv[1:]))\n' > "$MAIN/opt/hostguard.py"
printf '#!/bin/sh\nexit 1\n' > "$MAIN/bin/sleep"
cat > "$MAIN/bin/repowise" <<'EOF2'
#!/bin/bash
for _ in $(seq 1 50); do [ -f "$POD_OPT/hostguard.py.args" ] && break; /bin/sleep 0.1; done
printf '%s\n%s\n' "$PWD" "$*" > "$POD_OPT/serve.args"
EOF2
chmod +x "$MAIN/opt/sync.sh" "$MAIN/bin/sleep" "$MAIN/bin/repowise"
run_main() { # run_main SYNC_RC: run.sh's main with the fakes, in a fresh state; prints nothing
  rm -f "$MAIN/opt/serve.args" "$MAIN/opt/hostguard.py.args"
  FAKE_SYNC_RC="$1" PATH="$MAIN/bin:$PATH" HOME="$MAIN/data/home" POD_OPT="$MAIN/opt" POD_DATA="$MAIN/data" \
    REPOWISE="$MAIN/bin/repowise" POD_REFRESH_MINUTES=1 bash "$HERE/pod/run.sh" >/dev/null 2>&1
}
refuses "run: a failed first sync with no index yet exits 1" 1 run_main 1
check "run: and serves nothing" test ! -e "$MAIN/opt/serve.args"
mkdir -p "$MAIN/data/workspace" && echo "version: 1" > "$MAIN/data/workspace/.repowise-workspace.yaml"
check "run: after a sync, serve runs" run_main 0
check "run: in the workspace" test "$(sed -n 1p "$MAIN/opt/serve.args")" = "$MAIN/data/workspace"
check "run: on loopback, API 7337 and UI 3000" \
  test "$(sed -n 2p "$MAIN/opt/serve.args")" = "serve --no-open --host 127.0.0.1 --port 7337 --ui-port 3000"
check "run: the host guard carries POD_PORT to the UI" \
  test "$(cat "$MAIN/opt/hostguard.py.args")" = "--listen 0.0.0.0:8080 --upstream 127.0.0.1:3000"
check "run: a failed sync with an index still serves it" run_main 1
check "run: the last index" test "$(sed -n 1p "$MAIN/opt/serve.args")" = "$MAIN/data/workspace"

# --- hostguard.py: only loopback-addressed browser requests reach the dashboard -----------------------
check "hostguard: loopback Host and Origin only, one request per connection (tests/test_hostguard.py)" \
  python3 -I "$HERE/tests/test_hostguard.py"
check "run: the published port goes through the host guard, not socat" \
  bash -c "grep -q 'hostguard.py\" --listen' '$HERE/pod/run.sh' && ! grep -qE '^[^#]*socat' '$HERE/pod/run.sh' '$HERE/Containerfile'"

# --- pins ----------------------------------------------------------------------------------------------
REQ="$HERE/requirements.txt"
version=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' "$HERE/pod/patch_repowise.py")
check "pins: the Containerfile builds the Repowise version the patch is for" \
  grep -qx "ARG REPOWISE_VERSION=$version" "$HERE/Containerfile"
for v in DO_NOT_TRACK=1 REPOWISE_TELEMETRY_DISABLED=1 REPOWISE_OFFLINE=1 LITELLM_OFFLINE_MODE=true \
         LITELLM_LOCAL_MODEL_COST_MAP=True NEXT_TELEMETRY_DISABLED=1 HF_HUB_DISABLE_TELEMETRY=1 HF_HUB_OFFLINE=1; do
  check "telemetry: the image sets $v" grep -qE "^\s+$v( \\\\)?\$" "$HERE/Containerfile"
done
check "pins: the UI bundle has a sha256" grep -qE '^ARG WEB_SHA256=[0-9a-f]{64}$' "$HERE/Containerfile"
check "pins: the base image is pinned by digest" \
  grep -qxE 'FROM docker\.io/library/node:24-bookworm-slim@sha256:[0-9a-f]{64}' "$HERE/Containerfile"
if [ -f "$REQ" ]; then
  check "pins: requirements.txt installs that Repowise" grep -qx "repowise==$version \\\\" "$REQ"
  check "pins: every requirement is pinned with a hash" python3 - "$REQ" <<'EOF'
import re, sys
text = open(sys.argv[1]).read().replace("\\\n", " ")
reqs = [l for l in text.splitlines() if l.strip() and not l.lstrip().startswith("#")]
bad = [l.split()[0] for l in reqs if not re.match(r"^[A-Za-z0-9._-]+==\S+ ", l) or "--hash=sha256:" not in l]
sys.exit(f"unpinned or unhashed: {bad}" if bad else 0)
EOF
  check "pins: lancedb is not installed" bash -c "! grep -qiE '^(lancedb|pylance|lance-namespace)==' '$REQ'"
else
  bad "pins: requirements.txt exists" "missing"
fi

# --- compose.yaml against agentbox's deploy contract ---------------------------------------------------
AB="${AGENTBOX_DIR:-$HERE/../agentbox}"
if [ -f "$AB/agentbox/deploycheck.py" ] && python3 -c "import yaml" 2>/dev/null; then
  check "compose: passes agentbox's deploy contract (port 3737 listed, no LAN address)" python3 - "$AB" "$HERE" <<'EOF'
import importlib.util, json, os, subprocess, sys, yaml
spec = importlib.util.spec_from_file_location("deploycheck", os.path.join(sys.argv[1], "agentbox", "deploycheck.py"))
dc = importlib.util.module_from_spec(spec); spec.loader.exec_module(dc)
root = sys.argv[2]
doc = yaml.safe_load(open(os.path.join(root, "compose.yaml")))
tracked = subprocess.run(["git", "-C", root, "ls-files"], capture_output=True, text=True).stdout.split()
ctx = {"compose": "compose.yaml", "lan_addr": "", "ports": [3737], "binds": [], "external": [], "root": root}
try:
    r = dc.check(doc, ctx, tracked)
except TypeError:
    sys.exit("deploycheck.check() takes other arguments now; update this test")
print(r.text())
sys.exit(1 if r.failed else 0)
EOF
else
  skip "compose: agentbox's deploy contract" "needs agentbox at $AB and PyYAML"
fi
check "compose: published on the host's 127.0.0.1 only" grep -qE '^\s+- "127\.0\.0\.1:[0-9]+:8080"$' "$HERE/compose.yaml"

# --- shell ---------------------------------------------------------------------------------------------
for f in pod/run.sh pod/sync.sh tests/run.sh; do check "shell: $f parses" bash -n "$HERE/$f"; done
if command -v shellcheck >/dev/null; then
  check "shell: shellcheck is clean" shellcheck "$HERE/pod/run.sh" "$HERE/pod/sync.sh" "$HERE/tests/run.sh" "$HERE/tests/e2e.sh"
else
  skip "shell: shellcheck" "not installed"
fi

printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" -eq 0 ] || exit 1
[ "$SKIP" -eq 0 ] || exit 3
