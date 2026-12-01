#!/bin/bash
# One sync round: clone or fast-forward every repo in POD_REPOS into $POD_DATA/workspace, then index with
# Repowise (init the first time, update after; a repo new to an existing workspace is added first).
#
# Usage: sync.sh (no arguments).
# Environment: POD_REPOS: comma- or space-separated https:// git URLs (from .env); no credentials, query,
#   file:// or ssh. Each clone is named after the URL's last path part (minus .git).
#   POD_DATA (default /data), REPOWISE (default: repowise on PATH).
# Exit: 0 when every repo synced and the index ran; 2 when refused before any clone (a bad URL, two URLs with
#   one name, a clone named `packages`, an empty POD_REPOS); 1 when a repo failed to clone or fetch or is a
#   clone of another URL (the others still sync and index); a failing repowise command's status otherwise.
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
    log "refused: '$url' is not a plain https:// URL (no credentials, query or other scheme)"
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
  printf '%s' "$name"
}

sync_repo() {
  local url="$1" name="$2" dir="$WS/$2"
  if [ ! -d "$dir/.git" ]; then
    log "cloning $name"
    GIT_TERMINAL_PROMPT=0 git clone --quiet --no-recurse-submodules "$url" "$dir"
    return
  fi
  # The configured URL, not `remote get-url`: that one applies url.insteadOf rewriting.
  local origin
  origin=$(git -C "$dir" config --get remote.origin.url || true)
  if [ "$origin" != "$url" ]; then
    log "refused: $dir is a clone of '$origin', not $url; remove it by hand"
    return 2
  fi
  GIT_TERMINAL_PROMPT=0 git -C "$dir" fetch --quiet --prune origin
  # The clone is the pod's own: its tracked files follow the remote's default branch exactly. Untracked
  # files (Repowise's .repowise/) stay.
  git -C "$dir" remote set-head origin --auto >/dev/null
  git -C "$dir" reset --quiet --hard origin/HEAD
}

main() {
  local raw url name failed=0
  declare -A seen=()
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
    if [ -n "${seen[$name]:-}" ]; then
      log "refused: $url and ${seen[$name]} would both clone into $name"
      return 2
    fi
    seen[$name]="$url"
    names+=("$name")
  done
  for name in "${names[@]}"; do
    if sync_repo "${seen[$name]}" "$name"; then
      seed_config "$WS/$name"
    else
      log "failed: $name (the rest still sync)"; failed=1
    fi
  done
  cd "$WS"
  # `init .` over one repo indexes it in place with no workspace file; a second repo makes the next init build one.
  # See docs/decisions.md, "1 Dec 2026: one repo is indexed in place; no clone named `packages`".
  if [ ! -f .repowise-workspace.yaml ] && [ "${#names[@]}" -eq 1 ] && [ -f "${names[0]}/.repowise/wiki.db" ]; then
    (cd "${names[0]}" && "$RW" update)
  elif [ ! -f .repowise-workspace.yaml ]; then
    log "first index of ${#names[@]} repos (minutes per repo)"
    "$RW" init . --yes --no-prose --all "${NO_AGENT_SETUP[@]}"
  else
    for name in "${names[@]}"; do
      if [ -d "$name/.git" ] && ! grep -qE "^- path: ${name}\$" .repowise-workspace.yaml; then
        log "adding $name to the workspace"
        # `workspace add` has none of init's agent switches but --no-save-key; tests/e2e.sh checks that it
        # and `update` leave the clones' tracked files alone.
        "$RW" workspace add "$name" --no-save-key
      fi
    done
    "$RW" update --workspace
  fi
  return $failed
}

main "$@"
