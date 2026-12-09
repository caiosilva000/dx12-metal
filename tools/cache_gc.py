#!/usr/bin/env python3
"""Tessera Shader & Pipeline Cache Garbage Collector (M5).

Trims ~/Library/Caches/d3d12mtl/{msc,archives}, ~/Library/Caches/tessera-vk,
and stale macOS Metal gpuarchiver-* directories using LRU eviction + OS-build staleness checks.
Zero sudo required.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path


def current_os_build() -> str:
    try:
        return subprocess.check_output(["sysctl", "-n", "kern.osversion"], text=True).strip()
    except Exception:
        return ""


def darwin_metal_cache_dir() -> Path | None:
    try:
        d = subprocess.check_output(["getconf", "DARWIN_USER_CACHE_DIR"], text=True).strip()
        if d:
            return Path(d) / "com.apple.metal"
    except Exception:
        pass
    return None


def scan_files(root: Path) -> list[tuple[float, int, Path]]:
    items: list[tuple[float, int, Path]] = []
    if not root.exists():
        return items
    for dirpath, _, filenames in os.walk(root):
        for fn in filenames:
            p = Path(dirpath) / fn
            try:
                st = p.stat()
                if p.is_file():
                    ts = max(st.st_atime, st.st_mtime)
                    items.append((ts, st.st_size, p))
            except OSError:
                pass
    return items


def format_mb(nbytes: int) -> str:
    return f"{nbytes / (1024 * 1024):.1f} MB"


def main() -> int:
    ap = argparse.ArgumentParser(description="Tessera shader/PSO cache LRU garbage collector")
    ap.add_argument("--max-gb", type=float, default=4.0, help="Maximum total cache budget in GB (default: 4.0)")
    ap.add_argument("--max-age-days", type=float, default=45.0, help="Evict unused entries older than N days (default: 45)")
    ap.add_argument("--dry-run", action="store_true", help="Report what would be deleted without modifying disk")
    ap.add_argument("--json", action="store_true", help="Output JSON summary")
    ap.add_argument("--quiet", action="store_true", help="Suppress human-readable output")
    args = ap.parse_args()

    home = Path.home()
    cache_roots = {
        "d3d12_msc": home / "Library/Caches/d3d12mtl/msc",
        "d3d12_archives": home / "Library/Caches/d3d12mtl/archives",
        "d3d12_root": home / "Library/Caches/d3d12mtl",
        "vk_cache": home / "Library/Caches/tessera-vk",
    }

    os_build = current_os_build()
    now = time.time()
    age_cutoff = now - max(1.0, args.max_age_days) * 86400.0
    max_bytes = int(max(0.25, args.max_gb) * (1024 ** 3))

    # Collect unique files across Tessera caches
    seen: set[Path] = set()
    all_files: list[tuple[float, int, Path, str]] = []
    bucket_bytes: dict[str, int] = {}

    for name, root in [
        ("d3d12_msc", cache_roots["d3d12_msc"]),
        ("d3d12_archives", cache_roots["d3d12_archives"]),
        ("vk_cache", cache_roots["vk_cache"]),
        ("d3d12_misc", cache_roots["d3d12_root"]),
    ]:
        total = 0
        for ts, sz, p in scan_files(root):
            rp = p.resolve()
            if rp in seen:
                continue
            seen.add(rp)
            all_files.append((ts, sz, p, name))
            total += sz
        bucket_bytes[name] = total

    removed_files = 0
    removed_bytes = 0
    stale_dirs_removed = 0
    kept: list[tuple[float, int, Path, str]] = []

    # 1. Remove stale OS-build .mtlar archives & files older than max-age-days
    for ts, sz, p, bucket in all_files:
        stale_os = (
            bucket == "d3d12_archives"
            and p.suffix == ".mtlar"
            and os_build
            and f"_{os_build}.mtlar" not in p.name
            and (now - ts) > 3600.0
        )
        expired = ts < age_cutoff
        if stale_os or expired:
            if not args.dry_run:
                try:
                    p.unlink()
                except OSError:
                    kept.append((ts, sz, p, bucket))
                    continue
            removed_files += 1
            removed_bytes += sz
        else:
            kept.append((ts, sz, p, bucket))

    # 2. LRU eviction if still above max_bytes
    kept.sort(key=lambda x: x[0])  # oldest first
    remaining_bytes = sum(x[1] for x in kept)
    for ts, sz, p, bucket in kept:
        if remaining_bytes <= max_bytes:
            break
        if not args.dry_run:
            try:
                p.unlink()
            except OSError:
                continue
        remaining_bytes -= sz
        removed_files += 1
        removed_bytes += sz

    # 3. Clean stale macOS Metal gpuarchiver-* temp directories (>1h old, MUL-04 companion)
    metal_dir = darwin_metal_cache_dir()
    if metal_dir and metal_dir.is_dir():
        try:
            for entry in metal_dir.iterdir():
                if entry.name.startswith("gpuarchiver-") and entry.is_dir():
                    try:
                        if now - entry.stat().st_mtime > 3600.0:
                            if not args.dry_run:
                                shutil.rmtree(entry, ignore_errors=True)
                            stale_dirs_removed += 1
                    except OSError:
                        pass
        except OSError:
            pass

    summary = {
        "os_build": os_build,
        "dry_run": args.dry_run,
        "budget_gb": args.max_gb,
        "buckets_before_bytes": bucket_bytes,
        "total_before_bytes": sum(bucket_bytes.values()),
        "removed_files": removed_files,
        "removed_bytes": removed_bytes,
        "stale_gpuarchiver_dirs": stale_dirs_removed,
        "remaining_bytes": remaining_bytes,
    }

    if args.json:
        print(json.dumps(summary, indent=2))
    elif not args.quiet:
        mode = "DRY-RUN" if args.dry_run else "CLEANED"
        print(f"[tessera cache_gc] ({mode}, OS {os_build}, budget {args.max_gb:.1f} GB)")
        for k, v in bucket_bytes.items():
            if v > 0:
                print(f"  {k:16s}: {format_mb(v)}")
        print(
            f"  Total before    : {format_mb(summary['total_before_bytes'])}\n"
            f"  Reclaimed       : {format_mb(removed_bytes)} ({removed_files} files, {stale_dirs_removed} stale gpuarchiver dirs)\n"
            f"  Remaining       : {format_mb(remaining_bytes)}"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
