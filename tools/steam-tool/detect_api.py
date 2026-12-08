#!/usr/bin/env python3
"""Which graphics API a Windows game uses: prints dx12, dx11, vulkan, dx9, dx8 or unknown.

Reads the PE import table of each executable given (and, for strings loaded at run time with
LoadLibrary, scans the file for the DLL names). D3D12 wins when an executable can use it (Unreal
loads its D3D12 RHI dynamically), then D3D11/10, Vulkan, D3D9/OpenGL, D3D8/DirectDraw.
Usage: detect_api.py <exe> [<exe> ...]"""
import struct, sys

NAMES = {
    'd3d12.dll': 'dx12', 'd3d12core.dll': 'dx12', 'd3d12rhi.dll': 'dx12',
    'd3d11.dll': 'dx11', 'd3d10.dll': 'dx11', 'd3d10_1.dll': 'dx11', 'd3d11rhi.dll': 'dx11',
    'vulkan-1.dll': 'vulkan', 'vulkanrhi.dll': 'vulkan',
    'd3d9.dll': 'dx9', 'opengl32.dll': 'dx9',
    'd3d8.dll': 'dx8', 'ddraw.dll': 'dx8',
}

def imports(data):
    try:
        pe = struct.unpack_from('<I', data, 0x3c)[0]
        if data[pe:pe + 4] != b'PE\0\0': return set()
        nsec = struct.unpack_from('<H', data, pe + 6)[0]
        optsz = struct.unpack_from('<H', data, pe + 20)[0]
        opt = pe + 24
        magic = struct.unpack_from('<H', data, opt)[0]
        dd = opt + (112 if magic == 0x20b else 96)
        imp_rva = struct.unpack_from('<I', data, dd + 8)[0]
        secs = [struct.unpack_from('<IIII', data, opt + optsz + i * 40 + 8) for i in range(nsec)]
        def off(rva):
            for vsize, va, rsize, raw in secs:
                if va <= rva < va + max(vsize, rsize): return rva - va + raw
            return None
        out, o = set(), off(imp_rva)
        while o is not None and o + 20 <= len(data):
            name_rva = struct.unpack_from('<I', data, o + 12)[0]
            if not name_rva: break
            n = off(name_rva)
            if n is None: break
            out.add(data[n:data.index(b'\0', n)].decode('latin-1').lower())
            o += 20
        return out
    except Exception:
        return set()

def apis(path):
    try: data = open(path, 'rb').read()
    except OSError: return set()
    found = {NAMES[i] for i in imports(data) if i in NAMES}
    low = data.lower()
    for name, api in NAMES.items():   # dynamically loaded (LoadLibrary("d3d12.dll"), UE RHI modules)
        if name.encode() in low or name.encode('utf-16-le') in low: found.add(api)
    return found

if __name__ == '__main__':
    found = set()
    for p in sys.argv[1:]: found |= apis(p)
    for api in ('dx12', 'dx11', 'vulkan', 'dx9', 'dx8'):
        if api in found:
            print(api); break
    else:
        print('unknown')
