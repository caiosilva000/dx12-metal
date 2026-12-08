#!/usr/bin/env python3
"""Detect host Apple Silicon M-series chip, GPU cores, CPU cores/threads, and real P-core clock.

Emits shell-safe assignments (eval-friendly) for tools/steam-tool/run, or human-readable output
with --dump. Keeps GPU vendor/PCI IDs separate so DLSS (0x10DE) and FSR FG (0x1002) hooks stay intact.
"""
import os
import re
import shlex
import subprocess
import sys

# Apple Silicon M-series catalog: (p_core_max_mhz, e_core_max_mhz, gpu_max_mhz, family)
APPLE_M_CATALOG = {
    "Apple M1":       (3204, 2064, 1278, "Apple7"),
    "Apple M1 Pro":   (3228, 2064, 1296, "Apple7"),
    "Apple M1 Max":   (3228, 2064, 1296, "Apple7"),
    "Apple M1 Ultra": (3228, 2064, 1296, "Apple7"),
    "Apple M2":       (3492, 2424, 1398, "Apple8"),
    "Apple M2 Pro":   (3504, 2424, 1398, "Apple8"),
    "Apple M2 Max":   (3504, 2424, 1398, "Apple8"),
    "Apple M2 Ultra": (3504, 2424, 1398, "Apple8"),
    "Apple M3":       (4056, 2748, 1380, "Apple9"),
    "Apple M3 Pro":   (4056, 2748, 1380, "Apple9"),
    "Apple M3 Max":   (4056, 2748, 1380, "Apple9"),
    "Apple M3 Ultra": (4056, 2748, 1380, "Apple9"),
    "Apple M4":       (4404, 2892, 1470, "Apple9"),
    "Apple M4 Pro":   (4512, 2592, 1578, "Apple9"),
    "Apple M4 Max":   (4512, 2592, 1578, "Apple9"),
    "Apple M4 Ultra": (4512, 2592, 1578, "Apple9"),
    "Apple M5":       (4600, 2900, 1620, "Apple10"),
    "Apple M5 Pro":   (4650, 2900, 1650, "Apple10"),
    "Apple M5 Max":   (4650, 2900, 1650, "Apple10"),
    "Apple M5 Ultra": (4650, 2900, 1650, "Apple10"),
}


def run_cmd(cmd):
    try:
        out = subprocess.check_output(cmd, stderr=subprocess.DEVNULL, text=True, timeout=3)
        return out.strip()
    except Exception:
        return ""


def sysctl_str(name):
    return run_cmd(["/usr/sbin/sysctl", "-n", name])


def sysctl_int(name, default=0):
    val = sysctl_str(name)
    try:
        return int(val)
    except ValueError:
        return default


def query_agx():
    out = run_cmd(["/usr/sbin/ioreg", "-rc", "AGXAccelerator"])
    model = ""
    gpu_cores = 0
    if out:
        m = re.search(r'"model"\s*=\s*"([^"]+)"', out)
        if m:
            model = m.group(1).strip()
        c = re.search(r'"gpu-core-count"\s*=\s*(\d+)', out)
        if c:
            gpu_cores = int(c.group(1))
    return model, gpu_cores


def lookup_chip(brand):
    # Longest key match wins ("Apple M1 Pro" before "Apple M1")
    for key in sorted(APPLE_M_CATALOG.keys(), key=len, reverse=True):
        if key.lower() in brand.lower():
            return key, APPLE_M_CATALOG[key]
    # Future M-series fallback (e.g., Apple M6...)
    if "apple m" in brand.lower():
        return brand, (4600, 2900, 1620, "Apple10+")
    return brand or "Apple Silicon", (3500, 2400, 1400, "Apple")


def detect():
    brand = sysctl_str("machdep.cpu.brand_string") or "Apple Silicon"
    ncpu = sysctl_int("hw.ncpu", os.cpu_count() or 8)
    p_cores = sysctl_int("hw.perflevel0.physicalcpu", 0)
    e_cores = sysctl_int("hw.perflevel1.physicalcpu", 0)
    gpu_model, gpu_cores = query_agx()

    chip, (p_mhz, e_mhz, gpu_mhz, family) = lookup_chip(brand)
    if not gpu_model:
        gpu_model = chip

    if gpu_cores > 0:
        gpu_name = f"{gpu_model} ({gpu_cores}-Core GPU)"
    else:
        gpu_name = gpu_model

    ghz = p_mhz / 1000.0
    if p_cores > 0 and e_cores > 0:
        cpu_name = f"{chip} {ncpu}-Core ({p_cores}P+{e_cores}E) @ {ghz:.2f}GHz"
    else:
        cpu_name = f"{chip} {ncpu}-Core @ {ghz:.2f}GHz"

    return {
        "APPLE_CHIP": chip,
        "APPLE_FAMILY": family,
        "APPLE_GPU_NAME": gpu_name,
        "APPLE_GPU_CORES": str(gpu_cores),
        "APPLE_GPU_MHZ": str(gpu_mhz),
        "APPLE_CPU_NAME": cpu_name,
        "APPLE_CPU_MHZ": str(p_mhz),
        "APPLE_CPU_ECORE_MHZ": str(e_mhz),
        "APPLE_CPU_THREADS": str(ncpu),
        "APPLE_CPU_PCORES": str(p_cores),
        "APPLE_CPU_ECORES": str(e_cores),
    }


def main():
    info = detect()
    if "--dump" in sys.argv:
        for k, v in info.items():
            print(f"{k}={v}")
    else:
        for k, v in info.items():
            print(f"{k}={shlex.quote(v)}")


if __name__ == "__main__":
    main()
