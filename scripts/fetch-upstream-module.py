#!/usr/bin/env python3
"""Fetch one GNOME upstream module described by gnome-build-meta.lock.json.

Usage: fetch-upstream-module.py LOCKFILE MODULE DEST CACHE_DIR

The source is extracted (or checked out at the locked commit) into DEST,
and locked subprojects are placed in their subproject directories.  The
packagefiles overlay from a wrap's patch_directory is applied when present.
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys

# Fallbacks used only when the resolver has not added the freedesktop-sdk
# wayland entries to the lockfile yet.
FALLBACKS = {
    "wayland": {
        "version": "1.26.0",
        "tag": "1.26.0",
        "repo_url": "https://gitlab.freedesktop.org/wayland/wayland.git",
    },
    "wayland-protocols": {
        "version": "1.50",
        "tag": "1.50",
        "repo_url": "https://gitlab.freedesktop.org/wayland/wayland-protocols.git",
    },
}


def run(cmd, cwd=None):
    subprocess.run(cmd, cwd=cwd, check=True)


def commit_from_entry(entry):
    commit = entry.get("commit")
    if commit:
        return commit
    ref = entry.get("ref") or ""
    if "-0-g" in ref:
        return ref.split("-0-g")[-1]
    return None


def fetch_git(repo_url, dest, commit=None, tag=None):
    os.makedirs(dest, exist_ok=True)
    run(["git", "init", "-q"], cwd=dest)
    run(["git", "remote", "add", "origin", repo_url], cwd=dest)
    if commit:
        r = subprocess.run(
            ["git", "fetch", "--depth", "1", "origin", commit],
            cwd=dest,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if r.returncode == 0:
            run(["git", "checkout", "-q", "FETCH_HEAD"], cwd=dest)
        else:
            run(["git", "fetch", "origin"], cwd=dest)
            run(["git", "checkout", "-q", commit], cwd=dest)
    elif tag:
        run(["git", "fetch", "--depth", "1", "origin", f"refs/tags/{tag}"], cwd=dest)
        run(["git", "checkout", "-q", "FETCH_HEAD"], cwd=dest)
    else:
        raise SystemExit(f"No commit or tag for {repo_url}")
    shutil.rmtree(os.path.join(dest, ".git"), ignore_errors=True)


def apply_packagefiles(src_root, sp_dir, sp_name):
    overlay = os.path.join(src_root, "subprojects", "packagefiles", sp_name)
    if not os.path.isdir(overlay):
        return
    for root, _dirs, files in os.walk(overlay):
        rel = os.path.relpath(root, overlay)
        target_dir = sp_dir if rel == "." else os.path.join(sp_dir, rel)
        os.makedirs(target_dir, exist_ok=True)
        for name in files:
            shutil.copy2(os.path.join(root, name), os.path.join(target_dir, name))


def main():
    if len(sys.argv) != 5:
        raise SystemExit(__doc__)
    lockfile, module, dest, cache_dir = sys.argv[1:]
    with open(lockfile) as f:
        lock = json.load(f)
    entry = lock.get("modules", {}).get(module)
    if entry is None:
        entry = FALLBACKS.get(module)
        if entry is None:
            raise SystemExit(f"Module {module!r} is not in {lockfile}")

    if os.path.islink(dest):
        os.unlink(dest)
    elif os.path.exists(dest):
        shutil.rmtree(dest)
    os.makedirs(dest)

    tar_url = entry.get("tar_url")
    if tar_url:
        tar_dir = os.path.join(cache_dir, "tarballs")
        os.makedirs(tar_dir, exist_ok=True)
        filename = os.path.basename(tar_url.split("?")[0])
        tar_path = os.path.join(tar_dir, filename)
        expected = entry.get("tar_sha256")
        need_download = True
        if os.path.isfile(tar_path):
            if not expected:
                need_download = False
            else:
                h = hashlib.sha256(open(tar_path, "rb").read()).hexdigest()
                if h == expected:
                    need_download = False
                else:
                    os.unlink(tar_path)
        if need_download:
            print(f"Fetching {module} {entry.get('version')} from {tar_url}", flush=True)
            run([
                "curl", "-fsSL", "--retry", "3", "--retry-delay", "2",
                "-o", tar_path, tar_url,
            ])
            if expected:
                h = hashlib.sha256(open(tar_path, "rb").read()).hexdigest()
                if h != expected:
                    os.unlink(tar_path)
                    raise SystemExit(
                        f"sha256 mismatch for {module}: got {h}, want {expected}"
                    )
        run(["tar", "-xf", tar_path, "-C", dest, "--strip-components=1"])
    else:
        repo_url = entry.get("repo_url")
        if not repo_url:
            raise SystemExit(f"Module {module!r} has neither tar_url nor repo_url")
        commit = commit_from_entry(entry)
        tag = entry.get("tag")
        print(f"Fetching {module} {entry.get('version')} from {repo_url}", flush=True)
        fetch_git(repo_url, dest, commit=commit, tag=tag)

    for sp in entry.get("subprojects", []):
        sp_dir = os.path.join(dest, sp["directory"])
        if os.path.exists(sp_dir):
            shutil.rmtree(sp_dir)
        print(f"  subproject {sp['name']} {sp['commit']}", flush=True)
        fetch_git(sp["repo_url"], sp_dir, commit=sp.get("commit"), tag=sp.get("tag"))
        apply_packagefiles(dest, sp_dir, sp["name"])

    # Apply packagefiles overlays for bundled subprojects (e.g. tinysparql's
    # libstemmer_c and gnome-desktop's qrcodegen).
    if os.path.isdir(os.path.join(dest, "subprojects", "packagefiles")):
        subprocess.run(
            ["meson", "subprojects", "packagefiles", "--apply"],
            cwd=dest,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )


if __name__ == "__main__":
    main()
