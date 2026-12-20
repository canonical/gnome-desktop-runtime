#!/usr/bin/env python3
"""Extract the Resolute deb closure for the remaining support packages.

The runtime rebuilds the GNOME stack from source.  Plain stage-packages
would pull the old GNOME 50 debs and collide with the source-built files,
so compute the dependency closure in a clean apt simulation, drop every
package that belongs to the core26 base (except explicit base roots we
still want from Resolute) and every package rebuilt from source, then
download and unpack the remaining debs.  Source-built files always win if
a remaining deb still contains the same path.
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile


def run(cmd, cwd=None, check=True, capture=False):
    return subprocess.run(
        cmd, cwd=cwd, check=check, text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def apt_source_names(packages):
    """Return mapping binary package -> source package name."""
    result = {}
    packages = list(packages)
    for i in range(0, len(packages), 100):
        chunk = packages[i:i + 100]
        out = run(["apt-cache", "show"] + chunk, capture=True).stdout
        for stanza in out.split("\n\n"):
            pkg = None
            src = None
            for line in stanza.splitlines():
                if line.startswith("Package: "):
                    pkg = line.split(": ", 1)[1].strip()
                elif line.startswith("Source: "):
                    src = line.split(": ", 1)[1].strip().split()[0]
            if pkg in chunk and pkg not in result:
                result[pkg] = src or pkg
    for pkg in packages:
        result.setdefault(pkg, pkg)
    return result


def merge_tree(src_root, dst_root):
    copied = 0
    skipped = 0
    for root, dirs, files in os.walk(src_root):
        rel = os.path.relpath(root, src_root)
        dst_dir = dst_root if rel == "." else os.path.join(dst_root, rel)
        if not os.path.isdir(dst_dir):
            os.makedirs(dst_dir, exist_ok=True)
            try:
                shutil.copystat(root, dst_dir)
            except OSError:
                pass
        for name in list(dirs) + files:
            src = os.path.join(root, name)
            dst = os.path.join(dst_dir, name)
            if os.path.islink(src):
                if os.path.lexists(dst):
                    skipped += 1
                    continue
                os.symlink(os.readlink(src), dst)
                copied += 1
            elif os.path.isdir(src):
                continue
            else:
                if os.path.lexists(dst):
                    skipped += 1
                    continue
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                shutil.copy2(src, dst)
                copied += 1
    return copied, skipped


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-packages-file", required=True)
    ap.add_argument("--roots-file", required=True)
    ap.add_argument("--rebuilt-sources-file", required=True)
    ap.add_argument("--stage", required=True)
    ap.add_argument("--work-dir", required=True)
    ap.add_argument("--explicit-base-roots", default="")
    ap.add_argument("--keep-binary-packages", default="")
    ap.add_argument("--exclude-binary-packages", default="")
    args = ap.parse_args()

    base = set(open(args.base_packages_file).read().split())
    roots = [l.strip() for l in open(args.roots_file) if l.strip()]
    rebuilt_sources = {
        l.strip() for l in open(args.rebuilt_sources_file) if l.strip()
    }
    explicit_base = set(filter(None, args.explicit_base_roots.split(",")))
    keep_binary = set(filter(None, args.keep_binary_packages.split(",")))
    exclude_binary = set(filter(None, args.exclude_binary_packages.split(",")))

    os.makedirs(args.work_dir, exist_ok=True)
    empty_status = os.path.join(args.work_dir, "empty-status")
    open(empty_status, "w").close()

    print("Resolving Resolute support package closure...", flush=True)
    r = run([
        "apt-get", "-s",
        "-o", f"Dir::State::status={empty_status}",
        "--no-install-recommends", "install",
    ] + roots, capture=True, check=False)
    if r.returncode != 0:
        sys.stderr.write(r.stdout)
        sys.stderr.write(r.stderr)
        raise SystemExit("apt-get simulation of stage roots failed")

    closure = set()
    for line in r.stdout.splitlines():
        if line.startswith("Inst "):
            closure.add(line.split()[1])

    filtered = set()
    for pkg in closure:
        if pkg in base and pkg not in explicit_base:
            continue
        filtered.add(pkg)

    src_map = apt_source_names(filtered)
    support = sorted(
        pkg for pkg in filtered
        if pkg not in exclude_binary
        and (
            src_map.get(pkg, pkg) not in rebuilt_sources
            or pkg in keep_binary
        )
    )
    print(
        f"Closure {len(closure)} packages; {len(support)} Resolute support "
        f"packages after base and source-build filtering.",
        flush=True,
    )

    debs_dir = os.path.join(args.work_dir, "debs")
    os.makedirs(debs_dir, exist_ok=True)
    missing = [p for p in support if not any(
        name.startswith(p + "_") and name.endswith(".deb")
        for name in os.listdir(debs_dir)
    )]
    for i in range(0, len(missing), 50):
        chunk = missing[i:i + 50]
        run(["apt-get", "download"] + chunk, cwd=debs_dir)

    extract_root = os.path.join(args.work_dir, "debs-root")
    if os.path.exists(extract_root):
        shutil.rmtree(extract_root)
    os.makedirs(extract_root)
    for name in sorted(os.listdir(debs_dir)):
        if not name.endswith(".deb"):
            continue
        pkg = name.split("_", 1)[0]
        if pkg not in support:
            continue
        run(["dpkg-deb", "-x", os.path.join(debs_dir, name), extract_root])

    copied, skipped = merge_tree(extract_root, args.stage)
    print(
        f"Merged {copied} support package paths into stage "
        f"({skipped} collisions kept source-built).",
        flush=True,
    )


if __name__ == "__main__":
    main()
