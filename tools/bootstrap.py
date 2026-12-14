#!/usr/bin/env python3
"""Install missing Goose and fixture inputs, verifying each against requirements.lock.json."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
from urllib.request import urlopen

import provenance

ROOT = provenance.ROOT


def match(name, field, actual, expected):
    if actual != expected:
        raise provenance.PrerequisiteError(f"{name}: expected {field} {expected}, got {actual}")


def checkout(directory, entry):
    def git(*args):
        subprocess.run(["git", *args], cwd=directory, check=True)

    revision = entry.get("base_commit") or entry["commit"]
    directory.mkdir()
    git("init", "--quiet")
    git("remote", "add", "origin", entry["repository"])
    git("fetch", "--depth=1", "--no-tags", "origin", revision)
    git("checkout", "--detach", revision)
    if "base_commit" in entry:
        git("apply", provenance.required(ROOT / "tools/compiler.patch"))


def download(directory, entry):
    archive = directory.parent / "release.tar.gz"
    with urlopen(entry["archive_url"], timeout=60) as source, archive.open("xb") as output:
        shutil.copyfileobj(source, output)
    match(entry["path"], "archive SHA256", provenance.sha256(archive), entry["archive_sha256"])
    with tarfile.open(archive, "r:gz") as release:
        release.extractall(directory.parent, filter="data")


def verify(directory, entry):
    name = entry["path"]
    if "repository" in entry:
        if not (directory / ".git").exists():
            raise provenance.PrerequisiteError(f"{name}: expected a Git checkout")
        source = provenance.repository(directory)
        if "base_commit" in entry:
            match(name, "base commit", source["head"], entry["base_commit"])
            match(name, "patched tree SHA256", source["sha256"], entry["patched_tree_sha256"])
            return
        match(name, "commit", source["head"], entry["commit"])
        match(name, "Git tree", source["base_tree"], entry["committed_tree"])
    else:
        source = provenance.inventory(directory)
        binary = provenance.required(directory / "goose")
        if not os.access(binary, os.X_OK):
            raise provenance.PrerequisiteError(f"{binary} is not executable")
        binary_hash = next(row["sha256"] for row in source["files"] if row["path"] == "goose")
        match(name, "binary SHA256", binary_hash, entry["binary_sha256"])
    match(name, "file count", source["file_count"], entry["file_count"])
    match(name, "tree SHA256", source["sha256"], entry["tree_sha256"])


def setup(entry, check):
    target = ROOT / entry["path"]
    if os.path.lexists(target):
        verify(target, entry)
    elif check:
        raise provenance.PrerequisiteError(f"missing {target}; run tools/bootstrap.py without --check")
    else:
        print(f"Installing {entry['path']}", flush=True)
        target.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=target.parent, prefix=".bootstrap-") as temp:
            staged = Path(temp) / target.name
            if "repository" in entry:
                checkout(staged, entry)
            else:
                download(staged, entry)
            verify(staged, entry)
            if os.path.lexists(target):
                raise provenance.PrerequisiteError(f"{target} appeared during setup; refusing to replace it")
            staged.rename(target)
    print(f"Verified {entry['path']}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify only; do not download or patch")
    args = parser.parse_args()
    try:
        for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"):
            if name in os.environ:
                raise provenance.PrerequisiteError(f"unset {name} before bootstrapping independent checkouts")
        lock = json.loads((ROOT / "requirements.lock.json").read_text())
        for entry in (lock["compiler"], *lock["source_repositories"], lock["original_distribution"]):
            setup(entry, args.check)
    except (provenance.PrerequisiteError, OSError, subprocess.CalledProcessError, json.JSONDecodeError,
            tarfile.TarError) as error:
        parser.exit(1, f"bootstrap: {error}\n")


if __name__ == "__main__":
    main()
