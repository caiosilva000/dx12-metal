#!/usr/bin/env python3
"""Pure binary PE, DualSense, AMD AGS version, and Vietnamese font registry helpers
extracted verbatim from tools/steam-tool/{run,mods_hw.sh,pad_config.sh}."""

from __future__ import annotations

import struct


def has_dualsense_bytes(data: bytes) -> bool:
    pats = (b"DualSense", "DualSense".encode("utf-16-le"))
    return any(x in data for x in pats)


def pe_uses_mscoree(data: bytes) -> bool:
    try:
        if len(data) < 0x40 or data[:2] != b"MZ":
            return False
        pe = struct.unpack_from("<I", data, 0x3C)[0]
        if pe + 24 > len(data) or data[pe : pe + 4] != b"PE\0\0":
            return False
        _, nsec, _, _, _, optsz, _ = struct.unpack_from("<HHIIIHH", data, pe + 4)
        opt_pos = pe + 24
        if optsz < 112 or opt_pos + optsz > len(data):
            return False
        opt = data[opt_pos : opt_pos + optsz]
        magic = struct.unpack_from("<H", opt, 0)[0]
        if magic == 0x20B:
            dd_off, ndd_off = 112, 108
        elif magic == 0x10B:
            dd_off, ndd_off = 96, 92
        else:
            return False
        num_dd = struct.unpack_from("<I", opt, ndd_off)[0]
        imp_rva = struct.unpack_from("<I", opt, dd_off + 8)[0] if num_dd > 1 and dd_off + 16 <= len(opt) else 0
        clr_rva = (
            struct.unpack_from("<I", opt, dd_off + 14 * 8)[0]
            if num_dd > 14 and dd_off + 15 * 8 <= len(opt)
            else 0
        )
        if clr_rva:
            return True
        if not imp_rva:
            return False
        sec_base = opt_pos + optsz
        secs = []
        for i in range(nsec):
            sh_off = sec_base + i * 40
            if sh_off + 40 > len(data):
                break
            vsz, va, rsz, raw = struct.unpack_from("<IIII", data, sh_off + 8)
            secs.append((va, vsz, raw, rsz))

        def r2o(rva: int) -> int | None:
            for va, vsz, raw, rsz in secs:
                if va <= rva < va + max(vsz, rsz):
                    return raw + (rva - va)
            return None

        off = r2o(imp_rva)
        if off is None:
            return False
        for i in range(512):
            d_off = off + i * 20
            if d_off + 20 > len(data):
                break
            name_rva = struct.unpack_from("<I", data, d_off + 12)[0]
            if not name_rva:
                break
            noff = r2o(name_rva)
            if noff is None or noff >= len(data):
                continue
            name = data[noff : noff + 64].split(b"\0", 1)[0].decode("latin1", "ignore").lower()
            if name == "mscoree.dll":
                return True
        return False
    except Exception:
        return False


def pe_malloc_compact_mb(data: bytes) -> str:
    try:
        if len(data) < 0x40 or data[:2] != b"MZ":
            return ""
        pe = struct.unpack_from("<I", data, 0x3C)[0]
        if pe + 24 > len(data) or data[pe : pe + 4] != b"PE\0\0":
            return ""
        _, _, _, _, _, optsz, chars = struct.unpack_from("<HHIIIHH", data, pe + 4)
        opt_pos = pe + 24
        read_len = min(optsz, 256)
        if read_len < 160 or opt_pos + read_len > len(data):
            return ""
        opt = data[opt_pos : opt_pos + read_len]
        if struct.unpack_from("<H", opt, 0)[0] != 0x20B:
            return ""
        imgbase = struct.unpack_from("<Q", opt, 24)[0]
        imgsz = struct.unpack_from("<I", opt, 56)[0]
        num_dd = struct.unpack_from("<I", opt, 108)[0]
        reloc_rva, reloc_sz = struct.unpack_from("<II", opt, 152) if num_dd > 5 else (0, 0)
        if imgbase >= 0x100000000 and imgsz >= 16 * 1024 * 1024 and ((chars & 1) or reloc_rva == 0 or reloc_sz == 0):
            return f"{imgsz / (1024 * 1024):.1f} MB"
        return ""
    except Exception:
        return ""


def pe_is_32bit(data: bytes) -> bool:
    try:
        if len(data) < 0x40 or data[:2] != b"MZ":
            return False
        pe = struct.unpack_from("<I", data, 0x3C)[0]
        if pe + 26 > len(data) or data[pe : pe + 4] != b"PE\0\0":
            return False
        return struct.unpack_from("<H", data, pe + 24)[0] == 0x10B
    except Exception:
        return False


def ags_version_str(data: bytes) -> str:
    j = data.find(b"\xbd\x04\xef\xfe")
    ms = struct.unpack_from("<I", data, j + 8)[0] if j >= 0 and j + 12 <= len(data) else 0
    return f"{ms >> 16}.{ms & 0xffff}"


def vi_fonts_reg_bytes() -> bytes:
    out = ["Windows Registry Editor Version 5.00", ""]
    subs = [
        ("Segoe UI", "Helvetica Neue"),
        ("Calibri", "Arial"),
        ("Cambria", "Times New Roman"),
        ("Consolas", "Menlo"),
        ("MS Shell Dlg", "Tahoma"),
        ("MS Shell Dlg 2", "Tahoma"),
        ("MS Sans Serif", "Tahoma"),
    ]
    out.append("[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontSubstitutes]")
    for k, v in subs:
        out.append(f'"{k}"="{v}"')
    out.append("")
    links = ["Arial.ttf,Arial", "Tahoma.ttf,Tahoma", "Times New Roman.ttf,Times New Roman"]
    blob = ("\0".join(links) + "\0\0").encode("utf-16-le")
    hex7 = "hex(7):" + ",".join(f"{b:02x}" for b in blob)
    out.append("[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink]")
    for fam in (
        "Segoe UI",
        "Arial",
        "Tahoma",
        "Times New Roman",
        "Calibri",
        "Verdana",
        "Microsoft Sans Serif",
        "MS Shell Dlg",
        "MS Shell Dlg 2",
    ):
        out.append(f'"{fam}"={hex7}')
    out.append("")
    return "\r\n".join(out).encode("ascii")
