# Repowise's local dashboard, built offline-ready: pinned Python packages (hashes), the patched indexer,
# and the web UI bundle checked against its sha256 so `repowise serve` never downloads it.
FROM docker.io/library/node:24-bookworm-slim

# Debian bookworm's python3 is 3.11 (Repowise needs >= 3.11); node is the image's (the UI needs >= 20).
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-venv git ca-certificates curl tini socat \
 && rm -rf /var/lib/apt/lists/*

# Every package pinned by hash, installed with --no-deps so the list is exactly what runs: lancedb and the
# packages only it needs are left out on purpose (pod/patch_repowise.py, docs/decisions.md).
COPY requirements.txt /opt/repowise/requirements.txt
RUN python3 -m venv /opt/repowise/venv \
 && /opt/repowise/venv/bin/pip install --no-cache-dir --disable-pip-version-check --no-deps --require-hashes \
      -r /opt/repowise/requirements.txt

COPY pod/patch_repowise.py /opt/repowise/patch_repowise.py
RUN /opt/repowise/venv/bin/python /opt/repowise/patch_repowise.py

# Repowise publishes no checksum for its UI bundle: this one was taken on 30 Nov 2026 (docs/decisions.md).
ARG REPOWISE_VERSION=0.62.0
ARG WEB_SHA256=3d45499d8a8069973775d4c779ffe8e7f062e8d2579acf037a0fafac90224af8
RUN curl -fsSL --retry 5 -o /tmp/web.tar.gz \
      "https://github.com/repowise-dev/repowise/releases/download/v${REPOWISE_VERSION}/repowise-web.tar.gz" \
 && echo "${WEB_SHA256}  /tmp/web.tar.gz" | sha256sum -c - \
 && mkdir -p /opt/repowise/web \
 && tar -xzf /tmp/web.tar.gz -C /opt/repowise/web --no-same-owner --no-same-permissions \
 && echo "${REPOWISE_VERSION}" > /opt/repowise/web/.version \
 && rm /tmp/web.tar.gz

COPY pod/run.sh pod/sync.sh /opt/repowise/

# The image's own unprivileged user. HOME is on the data volume: Repowise keeps a cache key and its copy of
# the UI there.
# Telemetry and phone-home, all off (docs/decisions.md, 1 Dec): Repowise's CLI and server telemetry and its
# PyPI version check stop on any of DO_NOT_TRACK, REPOWISE_TELEMETRY_DISABLED, REPOWISE_OFFLINE; the rest
# are the bundled libraries' own switches (litellm's model price list fetched at import, Next.js,
# huggingface-hub), set though the pod's paths do not reach them.
USER node
ENV PATH=/opt/repowise/venv/bin:$PATH \
    HOME=/data/home \
    POD_DATA=/data \
    REPOWISE_POD_NO_VECTORS=1 \
    REPOWISE_NO_OPEN=1 \
    REPOWISE_SKIP_EDITOR_SETUP=1 \
    DO_NOT_TRACK=1 \
    REPOWISE_TELEMETRY_DISABLED=1 \
    REPOWISE_OFFLINE=1 \
    LITELLM_OFFLINE_MODE=true \
    LITELLM_LOCAL_MODEL_COST_MAP=True \
    NEXT_TELEMETRY_DISABLED=1 \
    HF_HUB_DISABLE_TELEMETRY=1 \
    HF_HUB_OFFLINE=1
EXPOSE 8080
# tini -g: signals go to the whole process group (serve, its Node UI, socat, the refresh loop), and it
# reaps them; without it a stopped serve left its Node child running.
ENTRYPOINT ["tini", "-g", "--", "/opt/repowise/run.sh"]
