#!/usr/bin/env python3
"""Check public comparison scope, integrity and complete successful evidence."""
import hashlib
import json
from pathlib import Path
import sys
import tarfile

from bench_support import invalid_reasons
from benchmark_readme import verify as verify_readme

ALLOWED = {"direct", "gateway", "litellm", "bifrost"}
PREFIX = "gateway/bench/published/"


def check(files):
    if 'README.md' in files:
        verify_readme(files)
    runs = [p for p in files if p.startswith(PREFIX) and p.endswith(".json")]
    if not runs:
        raise ValueError("no public comparison evidence")
    for path in runs:
        run = json.loads(files[path])
        columns = set(run["columns"])
        if columns not in (ALLOWED, ALLOWED | {"litellm-rust"}):
            raise ValueError(f"{path}: expected public comparators only, optionally including LiteLLM Rust")
        if run["schema_version"] != 2 or run["settings"]["KOSMOY_BENCH_UPSTREAM"] != "mock":
            raise ValueError(f"{path}: expected schema-v2 mock evidence")
        if "/rejected/" in path:
            if run["valid"] is not False or not run["invalid_reasons"]:
                raise ValueError(f"{path}: rejected run must retain failure reasons")
            continue
        if run["valid"] is not True or run["invalid_reasons"]:
            raise ValueError(f"{path}: invalid success evidence")
        if "litellm-rust" in columns:
            if run["settings"].get("KOSMOY_BENCH_STREAM") == "true" or not run.get("compatibility_exceptions", {}).get("litellm-rust"):
                raise ValueError(f"{path}: Rust requires buffered workload and explicit metadata exception")
        rounds = int(run["settings"]["KOSMOY_BENCH_ROUNDS"])
        if rounds < len(columns) or rounds % len(columns):
            raise ValueError(f"{path}: pass positions must be balanced")
        for column in run["columns"].values():
            if len(column["rounds"]) != rounds:
                raise ValueError(f"{path}: incomplete rounds")
            for sample in column["rounds"]:
                if invalid_reasons(sample) or not any("containers" in s for s in sample["resource_samples"]):
                    raise ValueError(f"{path}: invalid timed pass")
    for path, data in files.items():
        if not path.startswith(PREFIX) or Path(path).name not in ("SHA256SUMS", "SOURCE_SHA256SUMS"):
            continue
        base = str(Path(path).parent) + "/" if Path(path).name == "SHA256SUMS" else ""
        for line in data.decode().splitlines():
            digest, name = line.split("  ", 1)
            if hashlib.sha256(files[base + name]).hexdigest() != digest:
                raise ValueError(f"{path}: checksum mismatch for {name}")


def main():
    if len(sys.argv) == 2:
        with tarfile.open(sys.argv[1]) as archive:
            files = {p.name.split("/", 1)[1]: archive.extractfile(p).read()
                     for p in archive if p.isfile()}
    else:
        root = Path(__file__).resolve().parent.parent
        import subprocess
        names = subprocess.check_output(["git", "ls-files", "-z"], cwd=root).decode().split("\0")
        # Include newly prepared bundles as well as tracked inputs.
        names += [str(p.relative_to(root)) for p in (root / PREFIX).rglob("*") if p.is_file()]
        files = {p: (root / p).read_bytes() for p in names if p and (root / p).is_file()}
    check(files)
    print("Public comparison scope and checksums verified")


if __name__ == "__main__":
    main()
