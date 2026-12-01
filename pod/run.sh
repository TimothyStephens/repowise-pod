#!/bin/bash
# The pod's entrypoint (under tini -g): seed the web UI, sync once, refresh every POD_REFRESH_MINUTES,
# and serve the dashboard.
#
# Repowise listens on 127.0.0.1 only (API 7337, UI 3000): its API refuses non-local requests without a key,
# and the UI's own server forwards every API call, so the browser only ever reaches the UI. socat carries
# the container port (POD_PORT, 8080) to the UI; compose publishes that on the host's 127.0.0.1.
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
    rm -rf "$HOME/.repowise/web"
    mkdir -p "$HOME/.repowise"
    cp -a "$OPT/web" "$HOME/.repowise/web"
  fi
}

# serve_dir -> where serve must run: the workspace, or with a single repo (no workspace file) that repo's
# clone, where its index is.
serve_dir() {
  local d found=()
  if [ -f "$WS/.repowise-workspace.yaml" ]; then
    printf '%s' "$WS"
    return
  fi
  for d in "$WS"/*/.repowise/wiki.db; do
    [ -f "$d" ] && found+=("${d%/.repowise/wiki.db}")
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
  socat "TCP-LISTEN:$PORT,fork,reuseaddr" TCP:127.0.0.1:3000 &
  # serve shows the workspace (or the one repo) in its cwd. It also builds a `packages/web` it finds in a
  # PARENT of its cwd: the parents here are the workspace, $DATA and /, and sync.sh refuses a clone named
  # `packages`. A repo added later turns the index into a workspace: restart the pod (README).
  cd "$(serve_dir)"
  exec "$RW" serve --no-open --host 127.0.0.1 --port 7337 --ui-port 3000
}

[ "${POD_RUN_SOURCED:-}" = 1 ] || main "$@"
