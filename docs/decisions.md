# Decisions

## 30 Nov 2026: a separate pod, not part of agentbox

- **What:** Repowise's dashboard runs as its own live stack, deployed with `ab deploy` from this repo. It is
  not forked into the agentbox launcher, and not part of a profile's `./build.sh deploy`.
- **Why:** the launcher is stdlib-only and is the security boundary; Repowise is a large, fast-moving
  AGPL-3.0 application with a Node web UI. A pod pins one version, updates by a reviewed redeploy, and
  touches nothing in agentbox.

## 30 Nov 2026: clone from the remote, never bind a checkout

- **What:** the pod clones each repo in `POD_REPOS` over https into its volume and fetches on a timer.
- **Why:** Repowise keeps its index inside the repo (`.repowise/`), so it needs a checkout of its own; and
  `ab deploy` refuses a bind that overlaps any project's grant, because agents write there. Indexing what
  is pushed means indexing what you reviewed. Only plain https URLs are accepted (no credentials, ssh or
  file URLs); private repos are out of scope.

## 30 Nov 2026: no vector store; lancedb not installed, one function patched

- **What:** `requirements.txt` leaves out lancedb, pyarrow, overrides, deprecation, lance-namespace and
  lance-namespace-urllib3-client; `pod/patch_repowise.py` makes `build_vector_store`
  (`repowise/cli/providers/vector_store.py`) return None when `REPOWISE_POD_NO_VECTORS=1`.
- **Why:** LanceDB 0.42's x86-64 wheels need AVX2; on a CPU without it `import lancedb` dies with SIGILL
  (seen on the deploy host, 30 Nov), and `repowise init` 0.62.0 always opens a LanceDB store ("There is no
  in-memory fallback", in that function's docstring). Its docstring also says every caller treats None as
  "embedding is off for this run"; every other LanceDB path is guarded by `.repowise/lancedb` existing,
  and the server degrades to full-text search on ImportError. Trial: init, update and serve ran with no
  lancedb and the patch; Overview, Architecture, Knowledge Graph, Code Health, Dead code and Doc drift
  rendered. pyarrow is imported only inside lancedb_store's functions. Building LanceDB from source for the
  host's CPU was the alternative: a long Rust build to keep a feature (semantic search) the pod does not use.

## 30 Nov 2026: the UI bundle pinned by a hash taken by hand

- **What:** the `Containerfile` downloads `repowise-web.tar.gz` for the pinned version and checks
  `WEB_SHA256`, then puts it where `repowise serve` looks (`~/.repowise/web` with `.version`, seeded by
  `pod/run.sh`).
- **Why:** `serve` otherwise downloads it at first start with no checksum
  (`serve_cmd/_web_assets.py::_download_web`), and Repowise publishes none. The sha256 was taken on 30 Nov
  2026 from the v0.62.0 release asset (39,167,811 bytes).

## 30 Nov 2026: loopback inside, socat to the published port, 127.0.0.1 outside (socat replaced 9 Dec)

- **What:** `repowise serve --host 127.0.0.1`; socat forwards container port 8080 to the UI on 3000;
  compose publishes 127.0.0.1:3737 on the host.
- **Why:** Repowise's API refuses non-local requests unless `REPOWISE_API_KEY` is set
  (`serve_cmd/command.py::_configure_host_env`); the UI's Next.js middleware rewrites every API path to
  `REPOWISE_API_URL` server-side, so the browser needs only the UI. The host side stays on loopback: the
  pages render agent-written code, comments and names, and the API has write endpoints (sync, settings).

## 30 Nov 2026: serve runs from the workspace, under tini

- **What:** `run.sh` `cd`s to `/data/workspace` before `exec repowise serve`; the image's entrypoint is
  `tini -g`.
- **Why:** serve shows the workspace in its working directory, and it runs `npm install` and a build on a
  `packages/web/package.json` it finds in a parent of that directory (`_find_local_web`); the parents
  here are `/data` and `/`, which hold none. Stopping serve left its Node child running in the trial; tini
  signals and reaps the whole group.

## 30 Nov 2026: no `.env.example`

- **What:** the two variables are documented in the README instead of an example file.
- **Why:** the coding agent's permission settings deny writing `.env*` paths (a Claude Code deny rule, not
  agentbox's masking, which leaves `.env.example` visible); the file was left for the user to add if wanted,
  rather than written under another name.

## 1 Dec 2026: one repo is indexed in place; no clone named `packages`

- **What:** with one repo and no workspace file, `sync.sh` runs `repowise update` inside that clone, and
  `run.sh` serves from it; with two or more, the workspace. `sync.sh` refuses a clone named `packages`.
- **Why:** the end-to-end test found that `repowise init .` over a folder holding one repo indexes that repo
  in place and writes no `.repowise-workspace.yaml`, so every sync re-ran a full init and serve, started in
  the workspace folder, found no index. Serving from inside the clone makes the workspace folder a parent of
  serve's directory, where `_find_local_web` would build `packages/web`; hence the refusal. Going from one
  repo to two needs a pod restart for serve to show the workspace: supervising and restarting serve was more
  machinery than a once-only manual step.

## 1 Dec 2026: every clone gets an agent-off config before Repowise touches it

- **What:** `sync.sh` writes `.repowise/config.yaml` (editor_setup false, every `editor_files.*` false,
  onboarding, distill commands and hooks off) into a clone that has none, and sets
  `REPOWISE_SKIP_EDITOR_SETUP=1`.
- **Why:** `repowise workspace add` has no `--no-claude-md`; the end-to-end test saw it write
  `.claude/CLAUDE.md` into the added repo. init's switches write the same keys, so seeding them first makes
  init, add and update agree. tests/e2e.sh checks after every round that git sees nothing new in a clone but
  `.repowise/`, files hidden by `.git/info/exclude` included, and that none of the files Repowise's agent
  targets write (CLAUDE.md, AGENTS.md, .claude, .claude.json, .codex, .mcp.json, .cursor, .vscode, .kiro,
  copilot-instructions.md, opencode.json(c), opencode, .hermes, .codeium) exists under the data dir or HOME.

## 1 Dec 2026: every telemetry and phone-home switch off, audited

- **What:** the image sets DO_NOT_TRACK, REPOWISE_TELEMETRY_DISABLED, REPOWISE_OFFLINE, LITELLM_OFFLINE_MODE,
  LITELLM_LOCAL_MODEL_COST_MAP, NEXT_TELEMETRY_DISABLED, HF_HUB_DISABLE_TELEMETRY and HF_HUB_OFFLINE;
  tests/run.sh checks each.
- **Why, from the 0.62.0 source:** Repowise has two telemetry emitters, the CLI's
  (`cli/platform/settings.py`) and the server's (`core/platform/telemetry.py`), both posting to
  api.repowise.dev/telemetry/events and both off under any of the first three variables (the UI's
  `POST /api/telemetry/view`, answered 204 in the pod's log, goes to the server's emitter, whose `record_event`
  returns before sending: `server/routers/telemetry.py`, read 10 Dec); its PyPI version
  check (`core/upgrade/release.py::fetch_latest_version`, called by serve and update) is off under the same.
  litellm fetches its model price list from GitHub at import unless offline (`get_model_cost_map.py`);
  Repowise imports it only for model features, which the pod does not use. The UI bundle carries no
  analytics (searched for the usual services; the only hits were SVG attribute names). Left on, and
  user-initiated only: the "Help us improve Repowise" form posts to api.repowise.dev/feedback when
  submitted. Not telemetry but outbound: the browser loads contributors' avatars from
  avatars.githubusercontent.com, which tells GitHub which usernames the dashboard shows.

## 9 Dec 2026: a repo that tracks Repowise's own files is refused

- **What:** `sync.sh` clones with `--no-checkout` and refuses (exit 1, the clone removed) a repo whose tree holds
  `.repowise/` or `.repowise-workspace.yaml`; a later fetch that brings them in leaves the clone at its last
  commit and fails the round.
- **Why:** Repowise loads `<repo>/.repowise/.env` into its own environment before it runs git or node (init,
  update, workspace add, serve), so a committed `.env` with `GIT_CONFIG_*` or `NODE_OPTIONS` ran code in the pod
  (the 9 Dec review reproduced both); a tracked config or workspace file would override the agent-off config and
  the pod's workspace. Rejected: filtering the variables (an open list) or deleting the files after checkout
  (the next `reset --hard` restores them).

## 9 Dec 2026: a host guard, not socat, in front of the dashboard

- **What:** `pod/hostguard.py` replaces socat between the published port and the UI: it refuses (403) a request
  whose Host is not 127.0.0.1, localhost or [::1], or whose Origin (when sent) is not one of those, and sends
  every request upstream with `Connection: close` so each is checked.
- **Why:** the 9 Dec review showed the UI forwards every `/api/*` request to a keyless API whose CORS default is
  `*` (`server/app.py::_cors_settings`), and nothing checks Host: any website open in the browser could read
  the indexed code and call write routes (provider base URL, delete repo, resync), and a rebound name could do
  it same-origin. Rejected: only setting `REPOWISE_CORS_ORIGINS` (ties the image to the published port, which
  `compose.yaml` sets, and does nothing against rebinding); an API key (the UI would need it, and it would sit
  in the page).

## 9 Dec 2026: clone names Repowise's workspace scan skips are refused

- **What:** `sync.sh` refuses (exit 2, before any clone) a URL whose clone would be named `build`, `dist`,
  `target`, `vendor`, `coverage`, `htmlcov`, `venv`, `node_modules` or `site-packages`.
- **Why:** `repowise init .` finds repos with `core/workspace/scanner.py::scan_for_repos`, which never descends
  into those names (`_SCAN_SKIP_DIRS`, 0.62.0): such a clone was never indexed, no error said so, and every
  round ran a full init. Names starting with `.` or `_` are already refused by the name rule. Rejected: cloning
  into a different directory name (the clone name is the repo's alias in the dashboard and in the README's
  removal command; a renamed folder would surprise more than a refusal that names the cause).

## 9 Dec 2026: the base image is pinned by digest

- **What:** the `Containerfile` builds `FROM docker.io/library/node:24-bookworm-slim@sha256:115c0283...7d27b8`;
  `tests/run.sh` checks the line has a digest.
- **Why:** with the Python packages and the UI bundle pinned by hash, the base was the one input that could change
  under a redeploy unseen. The digest was taken on the host on 9 Dec 2026 (`podman pull`, then `podman image
  inspect --format '{{index .RepoDigests 0}}'`); the sandbox could not reach Docker Hub. The apt packages
  installed on top (python3, git, tini) are still unpinned, so the image is not fully reproducible. The tag stays
  in the line so a reader sees what the digest is. To bump: pull the tag on the host, take the new digest the
  same way, replace it, rebuild with `ab deploy`. Rejected: a `BASE_DIGEST` build argument like agentbox's
  Makefile (`ab deploy` builds with the compose file's defaults, so it would stay unset).

## 10 Dec 2026: POD_GITHUB_USER lists a user's public repos each round

- **What:** with `POD_GITHUB_USER` set, every sync reads `api.github.com/users/<user>/repos?type=owner` (pages of
  100, ten at most, unauthenticated, with curl) and syncs each repo that is not a fork, archived or disabled,
  beside `POD_REPOS`. Discovered repos whose clone name the pod refuses, or whose name a `POD_REPOS` repo already
  takes, are skipped with a log line, not refused (a user's repo list is not configuration the user typed). A repo
  with no commits is skipped and its empty clone removed, for every repo: an empty clone has no HEAD, and every
  later fetch round failed on it. A list that cannot be read fails the round (exit 1) and the known clones still
  sync.
- **Why:** Tim asked for the whole public account to be indexed, new repos included, without editing `.env` and
  redeploying. Indexing a new repo without a review step matches the pod's rule that what is pushed is what is
  indexed; it does mean a large new repo lengthens a round with no warning. Forks are left out because they are
  mostly other people's code; archived repos because they do not change.
- **Rejected:** a token (private repos are out of scope, and a key would sit in the pod; 60 requests an hour is
  far above one per 100 repos per round); listing in Python with urllib (curl is already in the image, and the
  tests fake it on PATH like they fake repowise); removing clones of repos that leave the list (a failed or
  partial listing would delete an index; removal stays manual, as for `POD_REPOS`).

## 10 Dec 2026: a repo whose index fails is taken out of the workspace; POD_GITHUB_SKIP

- **What:** a repo whose `workspace add` fails is removed from the workspace again (`workspace remove`), and so
  is one listed with no finished index (left by a stopped or killed round), which is then added again. Names in
  `POD_GITHUB_SKIP` are left out of the `POD_GITHUB_USER` listing and taken out of the workspace; their clones
  stay. A failed clone is tried once more in the same round.
- **Why:** on the first deploy with `POD_GITHUB_USER`, Repowise was SIGKILLed (out of memory, most likely)
  indexing the largest data repos. A killed `workspace add` has already listed the repo, and
  `update --workspace` is one process over all repos, so every later round died on it and no repo was updated.
  The data repos are not code worth indexing, so a skip list by name, not a memory limit raise, is the fix the
  user controls. GitHub reset the clone of a large repo twice in a row; one retry costs nothing on success.
- **Rejected:** a size limit from the API's `size` field (the size of a repo's git history does not predict
  what indexing it holds in memory, and a limit low enough to catch the data repos also drops code repos
  that carry large files); deleting a skipped repo's clone (removal of data stays manual, as for a repo that leaves the list);
  running `update` per repo to contain a kill (it would change how the workspace's cross-repo index is built).
