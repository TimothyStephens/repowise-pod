#!/bin/bash
# The pod's entrypoint (under tini -g): seed the web UI, sync once, run sync.sh every POD_REFRESH_MINUTES in
# the background, and exec `repowise serve` on 127.0.0.1 (API 7337, UI 3000); hostguard.py carries POD_PORT to
# the UI, for requests addressed to loopback only.
#
# Usage: run.sh (no arguments). With POD_RUN_SOURCED=1, sourcing it only defines the functions (for tests).
# Environment: POD_REFRESH_MINUTES (whole minutes, default 30), POD_DATA (default /data), POD_OPT (default
#   /opt/repowise, holding web/, sync.sh and hostguard.py), POD_PORT (default 8080), REPOWISE (default: repowise on PATH),
#   HOME (the UI is seeded into $HOME/.repowise/web); sync.sh reads POD_REPOS.
# Exit: 2 for a bad POD_REFRESH_MINUTES; 1 when the first sync fails and there is no index yet; otherwise
#   the process becomes serve. A failed later sync is logged and the last index stays served.
# Why loopback and the guard: see docs/decisions.md, "9 Dec 2026: a host guard, not socat, in front of the dashboard".
set -euo pipefail

OPT="${POD_OPT:-/opt/repowise}"
DATA="${POD_DATA:-/data}"
WS="$DATA/workspace"
PORT="${POD_PORT:-8080}"
REFRESH="${POD_REFRESH_MINUTES:-30}"
RW="${REPOWISE:-repowise}"

log() { printf 'run: %s\n' "$*" >&2; }

# seed_ui -> $HOME/.repowise/web holds the image's UI bundle, so `serve` never downloads one. Its check is
# `server.js` plus a `.version` equal to the installed Repowise's (serve_cmd/_web_assets.py).
seed_ui() {
  local want have
  want=$(cat "$OPT/web/.version")
  have=$(cat "$HOME/.repowise/web/.version" 2>/dev/null || true)
  if [ "$want" != "$have" ] || [ ! -f "$HOME/.repowise/web/server.js" ]; then
    log "installing the web UI $want into $HOME/.repowise/web"
    # Copied beside it and renamed: a copy cut short must never pass the server.js + .version check.
    rm -rf "$HOME/.repowise/web" "$HOME/.repowise/web.new"
    mkdir -p "$HOME/.repowise"
    cp -a "$OPT/web" "$HOME/.repowise/web.new"
    mv "$HOME/.repowise/web.new" "$HOME/.repowise/web"
  fi
}

# serve_dir -> where serve must run: the workspace, or with a single repo (no workspace file) that repo's
# clone, where its finished index is.
serve_dir() {
  local d found=()
  if [ -f "$WS/.repowise-workspace.yaml" ]; then
    printf '%s' "$WS"
    return
  fi
  # Indexed = a finished sync (last_sync_commit), not wiki.db, which init creates at its start.
  for d in "$WS"/*/.repowise/state.json; do
    grep -qE '"last_sync_commit"[[:space:]]*:[[:space:]]*"[0-9a-f]{7,}"' "$d" 2>/dev/null \
      && found+=("${d%/.repowise/state.json}")
  done
  if [ "${#found[@]}" -eq 1 ]; then
    printf '%s' "${found[0]}"
  else
    printf '%s' "$WS"
  fi
}

refresh_loop() {
  while sleep "$((REFRESH * 60))"; do
    "$OPT/sync.sh" || log "sync failed; the dashboard keeps the last index"
  done
}

main() {
  if ! [[ "$REFRESH" =~ ^[1-9][0-9]*$ ]]; then
    log "POD_REFRESH_MINUTES must be a whole number of minutes, not '$REFRESH'"
    exit 2
  fi
  mkdir -p "$HOME" "$WS"
  seed_ui
  if ! "$OPT/sync.sh"; then
    [ "$(serve_dir)" != "$WS" ] || [ -f "$WS/.repowise-workspace.yaml" ] \
      || { log "the first sync failed and there is no index yet"; exit 1; }
    log "sync failed; serving the last index"
  fi
  refresh_loop &
  python3 -I "$OPT/hostguard.py" --listen "0.0.0.0:$PORT" --upstream 127.0.0.1:3000 &
  # serve shows its cwd and builds a `packages/web` found in any parent of it (sync.sh refuses that name).
  # See docs/decisions.md, "1 Dec 2026: one repo is indexed in place; no clone named `packages`".
  cd "$(serve_dir)"
  exec "$RW" serve --no-open --host 127.0.0.1 --port 7337 --ui-port 3000
}

[ "${POD_RUN_SOURCED:-}" = 1 ] || main "$@"
