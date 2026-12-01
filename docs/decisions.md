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

## 30 Nov 2026: loopback inside, socat to the published port, 127.0.0.1 outside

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
- **Why:** the sandbox this repo was written in denies writing any `.env*` path; the file was left for the
  user to add if wanted, rather than worked around under another name.
