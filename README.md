# repowise-pod

[Repowise](https://github.com/repowise-dev/repowise)'s local dashboard as a pod: the architecture map,
knowledge graph, code-health map, dead code and doc drift of your repositories, in a browser tab on this
machine. It runs as an agentbox live stack (`ab deploy`), outside every session; nothing in agentbox
changes.

It indexes what you have **pushed**: it clones each repo over https into its own volume and fetches on a
timer. It never sees a checkout an agent can write, and it needs no binds of agentbox grants (the deploy
gate refuses those anyway).

## What you get, and what not

- Built from code, with no model and no key: Overview, Architecture, Knowledge Graph, Code Health
  (map, findings, performance, dead code), Refactoring plans, Files, Symbols, Commits, Ownership, Doc drift.
- Not here: Chat and semantic search (they need a model provider or an embedder), Repowise's MCP server,
  hooks and agent setup. `repowise init` runs with every agent switch off (`pod/sync.sh`), so no
  `CLAUDE.md`, `AGENTS.md`, hooks or MCP entries are written anywhere.
- Search is full-text only: the pod has no vector store (below).

## Configure

The pod reads four variables from the project's real `.env` (gitignored; `ab deploy` copies it into the
deploy); set `POD_REPOS`, `POD_GITHUB_USER` or both:

```
POD_REPOS=https://github.com/<you>/<repo-a>.git,https://github.com/<you>/<repo-b>.git
POD_GITHUB_USER=<you>
POD_GITHUB_SKIP=<big-data-repo>,<another>
POD_REFRESH_MINUTES=30
```

- `POD_REPOS`: https:// git URLs, separated by commas or spaces. No credentials in the URL, no ssh or file URLs (refused).
  Each clone is named after the URL's last part; two URLs whose names match ignoring case are refused (Repowise lowercases them). Private repos
  are not supported.
- `POD_GITHUB_USER`: a GitHub user name. Each sync asks GitHub's public API for that user's repos and syncs
  every one that is not a fork, archived or empty, so a repo you create or make public is picked up on the next
  sync, with no deploy. The API allows 60 unauthenticated requests an hour per address; a sync uses one per 100
  repos (at most 1,000 repos). If the list cannot be read the sync fails, and the repos already cloned still
  sync. A repo whose name the pod refuses (below) is skipped with a log line each sync; so is one whose name
  another repo's clone already has. One that `POD_REPOS` also lists is synced once. A repo you delete, archive or
  make private stays in the dashboard until you remove it (below).
- `POD_GITHUB_SKIP`: names of `POD_GITHUB_USER`'s repos not to sync, separated by commas or spaces (case
  ignored). Use it for repos too big to index: Repowise holds a repo in memory while it indexes it, and the
  kernel kills it on one that does not fit. A skipped repo already in the workspace is taken out of it on the
  next sync; its clone stays in the volume until you delete it
  (`podman exec <container> rm -rf /data/workspace/<name>`). A repo `POD_REPOS` lists is synced anyway.
- A repo whose `workspace add` fails (killed, for one) is left out of the workspace, so the others still update;
  every sync tries it again and logs `failed: adding <name>` until you skip it. A clone the connection cuts
  short is tried once more in the same sync.
- `POD_REFRESH_MINUTES` (default 30, whole minutes): how often it fetches and re-indexes what changed.
- With a single repo Repowise makes no workspace: the repo is indexed in place and the dashboard serves it
  from there. Adding a second repo later turns the index into a workspace on the next sync; restart the pod
  (`podman restart <container>`) so the dashboard serves the workspace.
- A repo that tracks Repowise's own files (`.repowise/`, `.repowise-workspace.yaml`) is refused: Repowise
  loads `.repowise/.env` into its environment, which would let the repo run code in the pod. If a listed repo
  starts tracking them, its clone stays at the last commit and every sync reports it as failed.
- A clone may not be named `packages` (refused): `repowise serve` builds and runs a `packages/web` it finds
  in a parent of its directory.
- Nor `build`, `dist`, `target`, `vendor`, `coverage`, `htmlcov`, `venv`, `node_modules` or `site-packages`
  (refused): Repowise's workspace scan skips folders with those names, so the repo would never be indexed.
- A repo removed from `POD_REPOS` (or no longer listed for `POD_GITHUB_USER`) stays in the dashboard until you remove it from the volume:
  `podman exec -w /data/workspace <container> repowise workspace remove <alias>`, where the alias is the
  clone's name in lower case (`repowise workspace list` shows it), then delete the clone
  (`podman exec <container> rm -rf /data/workspace/<name>`).

## Deploy

`ab deploy` deploys a registered project's root, and a project's root may not sit inside another
project's grant. So deploy from a clone of this repo outside every grant, on the host:

```
git clone <this repo's remote> ~/pods/repowise-pod
cd ~/pods/repowise-pod
$EDITOR .env                                   # the two variables above, chmod 600
ab project add repowise-pod ~/pods/repowise-pod --preset build --deploy-port 3737
ab deploy repowise-pod --check
ab deploy repowise-pod --lan <this host's LAN address>:3737   # first deploy only
```

`ab deploy` needs this host's LAN address on every project's first deploy and stores it; the pod still
publishes on 127.0.0.1 only, because `compose.yaml` names that address and the deploy keeps it.

Then open <http://127.0.0.1:3737>; from another machine, tunnel it (`ssh -N -L 3737:127.0.0.1:3737 <host>`) and
open the same address there. The first index takes a few minutes per repository; the dashboard
answers once it is done (`podman logs` shows the progress). Updating the pod: pull into that clone,
`ab deploy repowise-pod` again (it shows the diff and asks).

The port is published on the host's 127.0.0.1 only, never on the LAN: the pages show code, comments and
names that agents wrote, rendered by a web app. To change the port, edit `compose.yaml` and the project's
`deploy_ports` together.

## How it is built

- `Containerfile`: Debian's Python 3.11 on the Node 24 image (pinned by digest); every Python package pinned by hash
  (`requirements.txt`, installed with `--no-deps`); the web UI bundle downloaded at build time and checked
  against a sha256 (Repowise publishes none, so it was taken by hand); `tini` as PID 1.
- `pod/run.sh`: seeds the UI into `$HOME/.repowise/web` (so `repowise serve` never downloads one), syncs
  (then again every `POD_REFRESH_MINUTES`), and serves on 127.0.0.1 inside the container.
- `pod/hostguard.py`: carries container port 8080 to the UI. The UI's own server forwards every API call
  (`/api/*`) to the API, which has no key, so anything that reaches the port can read and change the
  dashboard; the guard lets through only requests whose Host, and Origin when sent, is 127.0.0.1, localhost
  or [::1]. That stops another website open in your browser (cross-origin requests carry its Origin) and
  DNS rebinding (the hostile name is in the Host). Each request goes upstream on its own connection.
- `pod/sync.sh`: list `POD_GITHUB_USER`'s public repos (api.github.com), clone or fetch each repo (the clones follow the remote's default branch, force pushes
  included) and give each a Repowise config with every agent-facing file off; then `repowise init` the
  first time, and after that `repowise update` in the one clone, or `repowise workspace add` for a new
  repo (and `repowise workspace remove` for a skipped repo or one whose add failed) and
  `repowise update --workspace`.
- `pod/patch_repowise.py`: see "No vector store".
- Telemetry and phone-home are off (`REPOWISE_TELEMETRY_DISABLED`, `DO_NOT_TRACK`, `REPOWISE_OFFLINE`, and
  the bundled libraries' switches in the `Containerfile`; see `docs/decisions.md`). The container still
  has the deploy's normal egress, which the sync needs (GitHub, and api.github.com for `POD_GITHUB_USER`); the browser fetches contributors' avatars from
  avatars.githubusercontent.com.

## No vector store

LanceDB, Repowise's vector store, ships x86-64 wheels that need AVX2. On a CPU without it even
`import lancedb` dies with "Illegal instruction", which nothing can catch, and `repowise init` always
opens that store. So the image does not install lancedb (nor `pyarrow`, `overrides`, `deprecation` and
the two `lance-namespace` packages, which only it needs), and `pod/patch_repowise.py` makes
`build_vector_store` return None under `REPOWISE_POD_NO_VECTORS=1`, which the image sets. Repowise treats
None as "embedding off for this run" and a missing lancedb as "no vector index". The patch refuses to run
against any Repowise version but the pinned one, or if the lines it changes have moved.

## Bumping Repowise

1. `pip-compile --generate-hashes --strip-extras --allow-unsafe` on `repowise==<new>`, then drop the same
   six packages (the header of `requirements.txt` lists them).
2. Re-read `build_vector_store` in the new source and update `pod/patch_repowise.py` (its `VERSION` and
   lines).
3. Download the new `repowise-web.tar.gz`, take its sha256, and set `REPOWISE_VERSION` and `WEB_SHA256`
   in the `Containerfile`.
4. Re-audit telemetry and phone-home in the new source and UI bundle (what was checked, and where, is in
   `docs/decisions.md`, "every telemetry and phone-home switch off, audited"); add any new switch to the
   `Containerfile` and to the list `tests/run.sh` checks.
5. Re-read `_SCAN_SKIP_DIRS` in `repowise/core/workspace/scanner.py`: `pod/sync.sh` refuses those names.
6. Run the tests (below), then redeploy. `tests/e2e.sh` takes the version from `pod/patch_repowise.py`.

## Tests

```
bash tests/run.sh                    # offline: patch, sync (fake repowise), UI seeding, pins, compose contract
REPOWISE_SITE=<site-packages> bash tests/run.sh       # also patch a real Repowise install
REPOWISE_BIN=<venv>/bin REPOWISE_WEB=<extracted UI> bash tests/e2e.sh   # real Repowise, fixture repos
```

`tests/run.sh` checks `compose.yaml` against agentbox's deploy contract when agentbox's checkout is next
to this one (or at `AGENTBOX_DIR`). The image itself is built only by `ab deploy`, on the host.

## License

Repowise is AGPL-3.0; this repo only builds an image from its published packages and release bundle and
patches one function at build time. It is for your own machine.
