#!/bin/bash
# One sync round: clone or fast-forward every repo in POD_REPOS into $POD_DATA/workspace, then index with
# Repowise (init the first time, update after; a repo new to an existing workspace is added first).
#
# Usage: sync.sh (no arguments).
# Environment: POD_REPOS: comma- or space-separated https:// git URLs (from .env); no credentials, query,
#   file:// or ssh. Each clone is named after the URL's last path part (minus .git).
#   POD_DATA (default /data), REPOWISE (default: repowise on PATH).
# Exit: 0 when every repo synced and the index ran; 2 when refused before any clone (a bad URL, two URLs with
#   one name, a clone named `packages` or a name Repowise's workspace scan skips, an empty POD_REPOS); 1 when a repo failed to clone or fetch or is a
#   clone of another URL, tracks Repowise's own files, or could not be added to the workspace (the others still
#   sync and index); a failing repowise command's status otherwise.
# A repo removed from POD_REPOS stays in the workspace until you remove it by hand (README).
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

# repo_name URL -> the clone's directory name, or exit 2 for a URL this pod refuses.
repo_name() {
  local url="$1" name
  if ! [[ "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._~/-]+$ ]]; then
    # The credentials part is cut from the message: the container log keeps it, and restarts repeat it.
    log "refused: '$(sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1***@#' <<<"$url")' is not a plain https:// URL (no credentials, query or other scheme)"
    return 2
  fi
  name="${url%/}"; name="${name##*/}"; name="${name%.git}"
  if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    log "refused: '$url' gives no usable directory name"
    return 2
  fi
  # serve builds a `packages/web` it finds in a PARENT of its directory, and with one repo it runs inside
  # that clone, whose parent is the workspace: a clone named `packages` would be built and run.
  if [ "$name" = packages ]; then
    log "refused: '$url' would clone into 'packages', which repowise serve would build and run"
    return 2
  fi
  # `init .` never descends into these names (core/workspace/scanner.py, _SCAN_SKIP_DIRS): such a clone would
  # never be indexed, and every round would init again.
  case "$name" in
    build|dist|target|vendor|coverage|htmlcov|venv|node_modules|site-packages)
      log "refused: '$url' would clone into '$name', a name Repowise's workspace scan skips"
      return 2 ;;
  esac
  printf '%s' "$name"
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

# workspace_has NAME: true when the workspace file lists NAME (parsed: yaml.dump quotes names like '2048').
workspace_has() {
  python3 -c 'import sys, yaml
d = yaml.safe_load(open(".repowise-workspace.yaml")) or {}
sys.exit(0 if sys.argv[1] in [str(r.get("path")) for r in d.get("repos") or []] else 1)' "$1"
}

sync_repo() {
  local url="$1" name="$2" dir="$WS/$2"
  if [ ! -d "$dir/.git" ]; then
    log "cloning $name"
    GIT_TERMINAL_PROMPT=0 git clone --quiet --no-checkout --no-recurse-submodules "$url" "$dir" || return 1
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
  if [ "$origin" != "$url" ]; then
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
  local raw url name failed=0
  declare -A seen=() lower=()
  local names=()
  raw="${POD_REPOS:-}"
  raw="${raw//,/ }"
  if [ -z "${raw// /}" ]; then
    log "POD_REPOS is empty: set it in .env (README, 'Configure')"
    return 2
  fi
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
  local synced=()
  for name in "${names[@]}"; do
    if sync_repo "${seen[$name]}" "$name"; then
      seed_config "$WS/$name"
      synced+=("$name")
    else
      log "failed: $name (the rest still sync)"; failed=1
    fi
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
  if [ ! -f .repowise-workspace.yaml ] && [ "${#clones[@]}" -eq 1 ] && indexed "${clones[0]}"; then
    (cd "${clones[0]}" && "$RW" update)
  elif [ ! -f .repowise-workspace.yaml ]; then
    log "first index of ${#clones[@]} repos (minutes per repo)"
    "$RW" init . --yes --no-prose --all "${NO_AGENT_SETUP[@]}"
  else
    for name in "${synced[@]}"; do
      if ! workspace_has "$name"; then
        log "adding $name to the workspace"
        # `workspace add` has none of init's agent switches but --no-save-key; tests/e2e.sh checks that it
        # and `update` leave the clones' tracked files alone.
        "$RW" workspace add "$name" --no-save-key || { log "failed: adding $name"; failed=1; }
      fi
    done
    "$RW" update --workspace
  fi
  return $failed
}

main "$@"
