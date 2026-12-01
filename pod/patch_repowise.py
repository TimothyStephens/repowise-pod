#!/usr/bin/env python3
"""Patch the installed Repowise so it indexes without a vector store (docs/decisions.md, 30 Nov 2026).

LanceDB's x86-64 wheels use AVX2: on a CPU without it even `import lancedb` dies with SIGILL, which no
`except` can catch. The image does not install lancedb, and this patch makes the one place that always
opens a LanceDB store, `build_vector_store`, return None when REPOWISE_POD_NO_VECTORS=1. Repowise documents
None as "embedding is off for this run"; every other LanceDB path is guarded by `.repowise/lancedb`
existing, which then never happens, and the server treats a missing lancedb as "no vector index".
Full-text search keeps working; semantic search needs an embedder, which this pod does not use anyway.

Refuses, and fails the build, when the version or the patched lines are not the ones this was written
against, or when lancedb is installed: a Repowise bump is then a deliberate change to this file.

    patch_repowise.py [SITE_PACKAGES]     (default: the running interpreter's)
"""
import importlib.util
import os
import sys
import sysconfig

VERSION = "0.62.0"
TARGET = os.path.join("repowise", "cli", "providers", "vector_store.py")
OLD = '''    from repowise.core.persistence.vector_store import LanceDBVectorStore

    lance_dir = repo_path / ".repowise" / "lancedb"
    if _mock_would_clobber(lance_dir, embedder):'''
NEW = '''    import os

    if os.environ.get("REPOWISE_POD_NO_VECTORS") == "1":
        # repowise-pod: no vector store (LanceDB's wheels need AVX2; see the pod's docs/decisions.md).
        return None
    from repowise.core.persistence.vector_store import LanceDBVectorStore

    lance_dir = repo_path / ".repowise" / "lancedb"
    if _mock_would_clobber(lance_dir, embedder):'''


def installed_version(site):
    for name in os.listdir(site):
        if name.startswith("repowise-") and name.endswith(".dist-info"):
            return name[len("repowise-"):-len(".dist-info")]
    return None


def patch(site):
    version = installed_version(site)
    if version != VERSION:
        raise SystemExit(f"patch_repowise: Repowise {version} installed, this patch is for {VERSION}")
    path = os.path.join(site, TARGET)
    with open(path, encoding="utf-8") as f:
        text = f.read()
    if text.count(NEW) == 1:
        return "already patched"
    if text.count(OLD) != 1:
        raise SystemExit(f"patch_repowise: {TARGET} does not hold the expected lines once; re-read the "
                         "change before bumping Repowise")
    with open(path, "w", encoding="utf-8") as f:
        f.write(text.replace(OLD, NEW))
    return "patched"


def main(argv):
    site = argv[1] if len(argv) > 1 else sysconfig.get_paths()["purelib"]
    # find_spec only reads the file system: it never runs lancedb's native code.
    if os.path.isdir(os.path.join(site, "lancedb")) or (len(argv) == 1 and importlib.util.find_spec("lancedb")):
        raise SystemExit("patch_repowise: lancedb is installed; it crashes on CPUs without AVX2 and must not be")
    print(f"patch_repowise: {patch(site)} {os.path.join(site, TARGET)}")


if __name__ == "__main__":
    main(sys.argv)
