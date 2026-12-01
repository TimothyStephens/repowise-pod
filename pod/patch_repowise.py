#!/usr/bin/env python3
"""Patch the installed Repowise so it indexes without a vector store.

    patch_repowise.py [SITE_PACKAGES]     (default: the running interpreter's purelib)

Rewrites `build_vector_store` in SITE_PACKAGES/repowise/cli/providers/vector_store.py (OLD -> NEW) so it
returns None when REPOWISE_POD_NO_VECTORS=1, which Repowise treats as "embedding is off for this run".
Prints "patched" or, for a file already patched, "already patched", with the file's path.

Exits non-zero with a message, changing nothing, when lancedb is installed, the installed Repowise is not
VERSION, or the file does not hold OLD exactly once: a Repowise bump is a deliberate change to this file.

Why: LanceDB's x86-64 wheels need AVX2 and `import lancedb` dies with SIGILL without it.
See docs/decisions.md, "30 Nov 2026: no vector store; lancedb not installed, one function patched".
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
    """The version in SITE's repowise-<version>.dist-info, or None when Repowise is not installed there."""
    for name in os.listdir(site):
        if name.startswith("repowise-") and name.endswith(".dist-info"):
            return name[len("repowise-"):-len(".dist-info")]
    return None


def patch(site):
    """Apply NEW to SITE's vector_store.py; return "patched" or "already patched", or raise SystemExit."""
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
