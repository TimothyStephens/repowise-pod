#!/bin/bash
# One sync round: clone or fast-forward every repo in POD_REPOS, and every public repo of POD_GITHUB_USER, into
# $POD_DATA/workspace, then index with Repowise (init the first time, update after; a repo new to an existing
# workspace is added first).
#
# Usage: sync.sh (no arguments).
# Environment: POD_REPOS: comma- or space-separated https:// git URLs (from .env); no credentials, query,
#   file:// or ssh. Each clone is named after the URL's last path part (minus .git).
#   POD_GITHUB_USER: a GitHub user name; each round lists the user's public repos (api.github.com, at most 1,000)
#   and syncs those that are not forks, archived or empty. One whose name the pod refuses, or that another repo's
#   clone name already takes, is skipped with a log line; one POD_REPOS lists too is synced once.
#   POD_GITHUB_SKIP: comma- or space-separated names of the user's repos not to sync (case aside); one already in
#   the workspace is taken out of it each round it is listed there (its clone stays: delete it by hand).
#   POD_REPOS wins over it.
#   POD_DATA (default /data), REPOWISE (default: repowise on PATH).
# Exit: 0 when every repo synced and the index ran; 2 when refused before any clone (a bad POD_REPOS URL, two
#   URLs with one name, a clone named `packages` or a name Repowise's workspace scan skips, a POD_GITHUB_USER that
#   is not a user name, both variables empty); 1 when the user's repos could not be listed, or a repo failed to
#   clone (after one retry) or fetch or is a clone of another URL, tracks Repowise's own files, or could not be
#   added to the workspace (it is left out of it, so the others still sync and index), or when nothing has been
#   cloned at all; a failing repowise command's status otherwise.
# A repo removed from POD_REPOS (or deleted, archived or made private on GitHub) stays in the workspace until you
# remove it by hand (README).
# Why https clones only: see docs/decisions.md, "30 Nov 2026: clone from the remote, never bind a checkout".
set -euo pipefail

DATA="${POD_DATA:-/data}"
WS="$DATA/workspace"
RW="${REPOWISE:-repowise}"
export REPOWISE_SKIP_EDITOR_SETUP=1   # Repowise registers nothing in editors' or agents' global config
# init writes nothing outside .repowise/ with these: no CLAUDE.md, AGENTS.md, hooks, MCP or editor config.
NO_AGENT_SETUP=(--no-claude-md --no-agents --no-codex --no-hook --no-distill-hook --no-editor-setup
                --no-save-key --no-onboarding)

log() { printf 'sync: %s\n' "$*" >&2; }

# seed_config DIR: give a clone with no config one with every agent-facing file off (keys: repowise/core/settings/areas).
# See docs/decisions.md, "1 Dec 2026: every clone gets an agent-off config before Repowise touches it".
seed_config() {
  [ -f "$1/.repowise/config.yaml" ] && return 0
  mkdir -p "$1/.repowise"
  cat > "$1/.repowise/config.yaml" <<'YAML'
enable_onboarding: false
embedder: mock
editor_setup: false
editor_files:
  claude_md: false
  agents_md: false
  cursor_rules: false
  kiro_steering: false
  vscode_mcp: false
distill:
  commands:
    enabled: false
hooks:
  read_skeleton: false
  search_digest: false
  read_reread: false
YAML
}

# repo_name URL [VERB] -> the clone's directory name, or exit 2 for a URL this pod refuses (logged as VERB,
# default "refused").
repo_name() {
  local url="$1" verb="${2:-refused}" name
  if ! [[ "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._~/-]+$ ]]; then
    # The credentials part is cut from the message: the container log keeps it, and restarts repeat it.
    log "$verb: '$(sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1***@#' <<<"$url")' is not a plain https:// URL (no credentials, query or other scheme)"
    return 2
  fi
  name="${url%/}"; name="${name##*/}"; name="${name%.git}"
  if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    log "$verb: '$url' gives no usable directory name"
    return 2
  fi
  # serve builds a `packages/web` it finds in a PARENT of its directory, and with one repo it runs inside
  # that clone, whose parent is the workspace: a clone named `packages` would be built and run.
  if [ "$name" = packages ]; then
    log "$verb: '$url' would clone into 'packages', which repowise serve would build and run"
    return 2
  fi
  # `init .` never descends into these names (core/workspace/scanner.py, _SCAN_SKIP_DIRS): such a clone would
  # never be indexed, and every round would init again.
  case "$name" in
    build|dist|target|vendor|coverage|htmlcov|venv|node_modules|site-packages)
      log "$verb: '$url' would clone into '$name', a name Repowise's workspace scan skips"
      return 2 ;;
  esac
  printf '%s' "$name"
}

# github_repos USER: print the clone URL of each public repo USER owns that is not a fork, archived or disabled,
# reading the API's pages of 100 until a short one (ten at most). Exit 1 when a page cannot be read or parsed.
# See docs/decisions.md, "10 Dec 2026: POD_GITHUB_USER lists a user's public repos each round".
github_repos() {
  local page body rc
  for page in 1 2 3 4 5 6 7 8 9 10; do
    body=$(curl -fsS --max-time 30 -H 'Accept: application/vnd.github+json' \
      "https://api.github.com/users/$1/repos?type=owner&per_page=100&page=$page") || return 1
    rc=0
    python3 -c 'import json, sys
repos = json.load(sys.stdin)
for r in repos:
    if not (r.get("fork") or r.get("archived") or r.get("disabled")):
        print(r["clone_url"])
sys.exit(0 if len(repos) == 100 else 3)' <<<"$body" || rc=$?
    case $rc in 0) ;; 3) return 0 ;; *) return 1 ;; esac
  done
  log "POD_GITHUB_USER $1: only the first 1,000 repos are synced"
}

# same_repo URL URL: true when both name one repo (case and a .git suffix aside, as GitHub treats them).
same_repo() {
  local a="${1,,}" b="${2,,}"
  a="${a%/}"; b="${b%/}"
  [ "${a%.git}" = "${b%.git}" ]
}

# tracks_repowise_files DIR REF: true when REF's tree holds Repowise's own files. Repowise loads
# <repo>/.repowise/.env into its environment (GIT_CONFIG_*, NODE_OPTIONS: code execution in the pod) and follows
# a tracked config or workspace file, so such a repo is never checked out.
# See docs/decisions.md, "9 Dec 2026: a repo that tracks Repowise's own files is refused".
tracks_repowise_files() {
  [ -n "$(git -C "$1" ls-tree -r --name-only "$2" -- .repowise .repowise-workspace.yaml)" ]
}

# indexed DIR: true when Repowise finished a sync of DIR (it writes last_sync_commit only at the end; wiki.db
# exists from the start of init).
indexed() {
  grep -qE '"last_sync_commit"[[:space:]]*:[[:space:]]*"[0-9a-f]{7,}"' "$1/.repowise/state.json" 2>/dev/null
}

# workspace_alias NAME: print the alias of the workspace repo whose path is NAME (case aside); exit 1 when the
# workspace file lists none. Parsed, not grepped: yaml.dump quotes names like '2048'.
workspace_alias() {
  python3 -c 'import sys, yaml
d = yaml.safe_load(open(".repowise-workspace.yaml")) or {}
for r in d.get("repos") or []:
    if str(r.get("path")).lower() == sys.argv[1].lower():
        print(r.get("alias") or r.get("path")); sys.exit(0)
sys.exit(1)' "$1"
}

# workspace_drop NAME WHY: take NAME out of the workspace if it is listed (its clone and .repowise/ stay).
workspace_drop() {
  local alias
  alias=$(workspace_alias "$1") || return 0
  log "taking $1 out of the workspace: $2"
  "$RW" workspace remove "$alias" >/dev/null
}

# clone URL DIR: one clone attempt; an interrupted one leaves nothing behind.
clone() {
  GIT_TERMINAL_PROMPT=0 git clone --quiet --no-checkout --no-recurse-submodules "$1" "$2" || { rm -rf "$2"; return 1; }
}

# sync_repo URL NAME: clone or fast-forward NAME. Exit 0 synced; 3 skipped (an empty repo, nothing cloned);
# 1 failed; 2 a clone of another URL.
sync_repo() {
  local url="$1" name="$2" dir="$WS/$2"
  if [ ! -d "$dir/.git" ]; then
    log "cloning $name"
    # GitHub resets the connection on big packs now and then; a second try usually gets through.
    if ! clone "$url" "$dir"; then
      log "clone of $name cut short; trying once more"
      clone "$url" "$dir" || return 1
    fi
    if ! git -C "$dir" rev-parse --verify --quiet HEAD >/dev/null; then
      log "skipped: $name has no commits yet"
      rm -rf "$dir"
      return 3
    fi
    if tracks_repowise_files "$dir" HEAD; then
      log "refused: $url tracks Repowise's own files (.repowise/ or .repowise-workspace.yaml)"
      rm -rf "$dir"
      return 1
    fi
    git -C "$dir" reset --quiet --hard HEAD || return 1
    return
  fi
  # The configured URL, not `remote get-url`: that one applies url.insteadOf rewriting.
  local origin
  origin=$(git -C "$dir" config --get remote.origin.url || true)
  if ! same_repo "$origin" "$url"; then
    log "refused: $dir is a clone of '$origin', not $url; remove it by hand"
    return 2
  fi
  # Called as an `if` condition, where set -e is off: every step returns its own failure.
  GIT_TERMINAL_PROMPT=0 git -C "$dir" fetch --quiet --prune origin || return 1
  git -C "$dir" remote set-head origin --auto >/dev/null || return 1
  if tracks_repowise_files "$dir" origin/HEAD; then
    log "refused: $url now tracks Repowise's own files; the clone stays at its last commit"
    return 1
  fi
  # The clone is the pod's own: its tracked files follow the remote's default branch exactly. Untracked
  # files (Repowise's .repowise/) stay.
  git -C "$dir" reset --quiet --hard origin/HEAD || return 1
}

main() {
  local raw url name user found rc skip failed=0
  declare -A seen=() lower=() skipped=()
  local names=()
  raw="${POD_REPOS:-}"
  raw="${raw//,/ }"
  user="${POD_GITHUB_USER:-}"
  if [ -z "${raw// /}" ] && [ -z "$user" ]; then
    log "POD_REPOS and POD_GITHUB_USER are both empty: set one in .env (README, 'Configure')"
    return 2
  fi
  # GitHub's rule for user names; the name goes into the API URL.
  if [ -n "$user" ] && ! [[ "$user" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]]; then
    log "refused: POD_GITHUB_USER '$user' is not a GitHub user name"
    return 2
  fi
  skip="${POD_GITHUB_SKIP:-}"
  for name in ${skip//,/ }; do skipped[${name,,}]=1; done
  mkdir -p "$WS"
  for url in $raw; do
    name=$(repo_name "$url") || return 2
    # Repowise keys workspace repos by the lowercased name: Alpha and alpha would collide there.
    if [ -n "${lower[${name,,}]:-}" ]; then
      log "refused: $url and ${lower[${name,,}]} would both be the workspace repo ${name,,}"
      return 2
    fi
    lower[${name,,}]="$url"
    seen[$name]="$url"
    names+=("$name")
  done
  if [ -n "$user" ]; then
    if found=$(github_repos "$user"); then
      for url in $found; do
        name=$(repo_name "$url" skipped) || continue
        [ -n "${skipped[${name,,}]:-}" ] && continue
        if [ -n "${lower[${name,,}]:-}" ]; then
          same_repo "$url" "${lower[${name,,}]}" ||
            log "skipped: $url (its clone name ${name,,} is taken by ${lower[${name,,}]})"
          continue
        fi
        lower[${name,,}]="$url"
        seen[$name]="$url"
        names+=("$name")
      done
    else
      log "failed: listing $user's repos on GitHub (the repos already known still sync)"; failed=1
    fi
  fi
  local synced=()
  for name in "${names[@]}"; do
    # As a condition (|| here), where set -e is off: sync_repo's own exit status is kept.
    rc=0; sync_repo "${seen[$name]}" "$name" || rc=$?
    case $rc in
      0) seed_config "$WS/$name"; synced+=("$name") ;;
      3) ;;
      *) log "failed: $name (the rest still sync)"; failed=1 ;;
    esac
  done
  cd "$WS"
  # An index cut short (the pod stopped during init) is started again: everything of it but the config goes.
  for name in "${synced[@]}"; do
    if [ -e "$name/.repowise/wiki.db" ] && ! indexed "$name"; then
      log "discarding the unfinished index of $name"
      find "$name/.repowise" -mindepth 1 -maxdepth 1 ! -name config.yaml -exec rm -rf {} +
    fi
  done
  # `init .` over one repo indexes it in place with no workspace file; a second repo makes the next init build one.
  # It counts the clones it finds, not POD_REPOS: one that failed to clone does not make a workspace.
  # See docs/decisions.md, "1 Dec 2026: one repo is indexed in place; no clone named `packages`".
  local clones=()
  for name in */.git; do [ -d "$name" ] && clones+=("${name%/.git}"); done
  if [ "${#clones[@]}" -eq 0 ]; then
    log "nothing to index: no repo has been cloned"
    return 1
  fi
  if [ ! -f .repowise-workspace.yaml ] && [ "${#clones[@]}" -eq 1 ] && indexed "${clones[0]}"; then
    (cd "${clones[0]}" && "$RW" update)
  elif [ ! -f .repowise-workspace.yaml ]; then
    log "first index of ${#clones[@]} repos (minutes per repo)"
    "$RW" init . --yes --no-prose --all "${NO_AGENT_SETUP[@]}"
  else
    for name in "${!skipped[@]}"; do
      [ -n "${lower[$name]:-}" ] || workspace_drop "$name" "POD_GITHUB_SKIP names it" || failed=1
    done
    for name in "${synced[@]}"; do
      # `update --workspace` never indexes a listed repo whose add did not finish (the pod stopped, or it was
      # killed): it is added again.
      if ! indexed "$name"; then workspace_drop "$name" "its index never finished" || failed=1; fi
      if ! workspace_alias "$name" >/dev/null; then
        log "adding $name to the workspace"
        # `workspace add` has none of init's agent switches but --no-save-key; tests/e2e.sh checks that it
        # and `update` leave the clones' tracked files alone.
        if ! "$RW" workspace add "$name" --no-save-key; then
          # Listed but unindexed, it would take down every `update --workspace` (one process for all repos).
          log "failed: adding $name (left out of the workspace; if it is too big to index, add it to POD_GITHUB_SKIP)"
          workspace_drop "$name" "its add failed" || true
          failed=1
        fi
      fi
    done
    "$RW" update --workspace
  fi
  return $failed
}

main "$@"
