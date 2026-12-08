#!/bin/bash
# Proxy-DLL mod/localization loader and Apple Silicon GPU/CPU identity reporting.
# Sourced by tools/steam-tool/run.

configure_auto_mods() {
    local launch_exe=${1:-}
    # Auto-load Vietnamese localization & proxy-DLL mods (UE4SS, BepInEx, RED4ext, CET, etc.).
    # Wine defaults to builtin for Windows system DLLs; any known proxy DLL placed next to the game
    # executable gets native,builtin without touching d3d12/dxgi/vulkan-1.
    [ -n "${exe_dir:-}" ] || exe_dir=$(dirname "${launch_exe:-.}")
    local mod_overrides="" gd mdir f base stem wdo
    local mod_dirs=()
    if [ "${D3D12METAL_AUTO_MODS:-1}" = 1 ]; then
        [ -d "$exe_dir" ] && mod_dirs+=("$exe_dir")
        if [ -n "${game_exe:-}" ]; then
            gd=$(dirname "$game_exe")
            [ -d "$gd" ] && [ "$gd" != "$exe_dir" ] && mod_dirs+=("$gd")
        fi
        [ -d "$exe_dir/bin/x64" ] && mod_dirs+=("$exe_dir/bin/x64")
        for mdir in ${mod_dirs[@]+"${mod_dirs[@]}"}; do
            for f in "$mdir"/*.dll "$mdir"/*.DLL; do
                [ -f "$f" ] || continue
                base=$(basename "$f")
                stem=$(printf '%s' "${base%.*}" | tr '[:upper:]' '[:lower:]')
                case "$stem" in
                    dwmapi|version|winmm|dinput8|dsound|winhttp|xinput1_3|xinput1_4|xinput9_1_0|wtsapi32|uxtheme|msimg32|powrprof|cryptsp|iphlpapi|wininet|dxva2|psapi)
                        case ";$mod_overrides;" in
                            *";${stem}=n,b;"*) ;;
                            *) mod_overrides="${mod_overrides:+${mod_overrides};}${stem}=n,b" ;;
                        esac ;;
                esac
            done
        done
    fi
    if [ -n "$mod_overrides" ] || [ -n "${DXM_EXTRA_DLLS:-}" ]; then
        wdo="${WINEDLLOVERRIDES:-mscoree,mshtml=}"
        [ -n "$mod_overrides" ] && wdo="${wdo};${mod_overrides}"
        [ -n "${DXM_EXTRA_DLLS:-}" ] && wdo="${wdo};${DXM_EXTRA_DLLS}"
        export WINEDLLOVERRIDES="$wdo"
    fi
}

configure_apple_hw_env() {
    # Apple Silicon M-series GPU & CPU identity (preserves VendorId for DLSS / AGS hooks).
    hw_cpu_name=""
    hw_cpu_mhz=""
    hw_cpu_threads=""
    if [ "${D3D12METAL_HW_ID:-1}" = 1 ]; then
        local hw_script="$SCRIPT_DIR/apple_hw.py"
        if [ -f "$hw_script" ]; then
            eval "$("$PY" -I "$hw_script" 2>/dev/null || true)"
        fi
        if [ -z "${D3D12MTL_GPU_NAME:-}" ] && [ -n "${APPLE_GPU_NAME:-}" ]; then
            export D3D12MTL_GPU_NAME="$APPLE_GPU_NAME"
        fi
        hw_cpu_name="${D3D12METAL_CPU_NAME:-${APPLE_CPU_NAME:-}}"
        hw_cpu_mhz="${D3D12METAL_CPU_MHZ:-${APPLE_CPU_MHZ:-}}"
        hw_cpu_threads="${D3D12METAL_CPU_THREADS:-${APPLE_CPU_THREADS:-}}"
        [ -n "$hw_cpu_name" ] && export PROCESSOR_IDENTIFIER="$hw_cpu_name"
    fi
}

apply_apple_cpu_registry() {
    # Populate Windows Registry + WMI CPU name, clock (~MHz), and thread count (volatile
    # CentralProcessor keys live inside the running wineserver, kept alive for 15 s until $LAUNCH attaches).
    [ "${D3D12METAL_HW_ID:-1}" = 1 ] && [ -n "${hw_cpu_name:-}" ] || return 0
    local cpu_reg="$data/tessera-cpu.reg"
    local cpu_n=${hw_cpu_threads:-8}
    local cpu_mhz_hex cpu_esc i=0
    cpu_mhz_hex=$(printf '%08x' "${hw_cpu_mhz:-3200}" 2>/dev/null || echo 00000c80)
    cpu_esc=$(printf '%s' "$hw_cpu_name" | sed 's/\\/\\\\/g; s/"/\\"/g')
    {
        printf 'Windows Registry Editor Version 5.00\r\n\r\n'
        printf '[HKEY_LOCAL_MACHINE\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment]\r\n'
        printf '"PROCESSOR_IDENTIFIER"="%s"\r\n' "$cpu_esc"
        printf '"NUMBER_OF_PROCESSORS"="%s"\r\n\r\n' "$cpu_n"
        while [ "$i" -lt "$cpu_n" ]; do
            printf '[HKEY_LOCAL_MACHINE\\HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\%d]\r\n' "$i"
            printf '"ProcessorNameString"="%s"\r\n' "$cpu_esc"
            printf '"VendorIdentifier"="Apple"\r\n'
            printf '"Identifier"="%s"\r\n' "$cpu_esc"
            printf '"~MHz"=dword:%s\r\n\r\n' "$cpu_mhz_hex"
            i=$((i + 1))
        done
    } > "$cpu_reg"
    [ -x "$wineserver" ] && WINEPREFIX="$compat/pfx" "$wineserver" -p15 2>/dev/null || true
    WINEPREFIX="$compat/pfx" WINEDEBUG=-all "${WINE_INSTALL:-$STOCK}/bin/wine" \
        reg import "$cpu_reg" >/dev/null 2>&1 || true
}

apply_vietnamese_fonts() {
    # Map Windows UI/game fonts to macOS Vietnamese-capable system fonts (Latin Extended Additional).
    # Runs once per prefix (marker $data/.tessera-vi-fonts); -dxm-no-vi-fonts disables.
    [ "${D3D12METAL_VI_FONTS:-1}" = 1 ] || return 0
    [ -d "$compat/pfx" ] && [ -x "${WINE_INSTALL:-$STOCK}/bin/wine" ] || return 0
    local marker="$data/.tessera-vi-fonts"
    [ ! -f "$marker" ] || return 0
    local vi_reg="$data/tessera-vi-fonts.reg"
    "$PY" -c '
import sys
out = ["Windows Registry Editor Version 5.00", ""]
subs = {
    "Segoe UI": "Helvetica Neue",
    "Calibri": "Arial",
    "Cambria": "Times New Roman",
    "Consolas": "Menlo",
    "MS Shell Dlg": "Tahoma",
    "MS Shell Dlg 2": "Tahoma",
    "MS Sans Serif": "Tahoma",
}
out.append("[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontSubstitutes]")
for k, v in subs.items():
    out.append(f"\"{k}\"=\"{v}\"")
out.append("")
links = ["Arial.ttf,Arial", "Tahoma.ttf,Tahoma", "Times New Roman.ttf,Times New Roman"]
blob = ("\0".join(links) + "\0\0").encode("utf-16-le")
hex7 = "hex(7):" + ",".join(f"{b:02x}" for b in blob)
out.append("[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink]")
for fam in ("Segoe UI", "Arial", "Tahoma", "Times New Roman", "Calibri", "Verdana", "Microsoft Sans Serif", "MS Shell Dlg", "MS Shell Dlg 2"):
    out.append(f"\"{fam}\"={hex7}")
out.append("")
open(sys.argv[1], "wb").write("\r\n".join(out).encode("ascii"))
' "$vi_reg" 2>/dev/null || return 0
    WINEPREFIX="$compat/pfx" WINEDEBUG=-all "${WINE_INSTALL:-$STOCK}/bin/wine" \
        reg import "$vi_reg" >/dev/null 2>&1 && printf '1\n' > "$marker" || true
}
