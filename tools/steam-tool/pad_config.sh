#!/bin/bash
# DualSense / PlayStation controller detection and per-game tessera-pad.conf writer.
# Sourced by tools/steam-tool/run.

configure_dualsense_pad() {
    local launch_exe=${1:-}
    [ -n "${exe_dir:-}" ] || exe_dir=$(dirname "${launch_exe:-.}")
    # PlayStation pads reach games as themselves (raw HID) when the game's executables name the
    # DualSense (Cyberpunk, Expedition 33); otherwise SDL/XInput (Elden Ring, Lies of P).
    if [ -z "${D3D12METAL_PAD_XINPUT:-}" ]; then
        local ds_target="${game_exe:-$launch_exe}"
        local ds_sig ds_cache
        ds_sig=$(stat -f '%m:%z' "$ds_target" 2>/dev/null || echo "")
        ds_cache="$data/.dualsense_probe"
        if [ -n "$ds_sig" ] && [ -f "$ds_cache" ] && [ "$(sed -n '1p' "$ds_cache")" = "$ds_sig" ]; then
            D3D12METAL_PAD_XINPUT=$(sed -n '2p' "$ds_cache")
        else
            D3D12METAL_PAD_XINPUT=1
            local ds_bin="${TESSERA_TOOLS:-$SCRIPT_DIR/tessera-tools}"
            if [ -x "$ds_bin" ]; then
                if "$ds_bin" dualsense-probe "$exe_dir" "${game_exe:-}" 2>>"$R/logs/steam-tool.log"; then D3D12METAL_PAD_XINPUT=0; fi
            elif "$PY" -I -c '
import os, sys
top = sys.argv[1]
files = [f for f in sys.argv[2:] if f]
deep = []
for root, dirs, names in os.walk(top):
    if root[len(top):].count(os.sep) >= 3:
        dirs[:] = []
    for n in names:
        if n.lower().endswith(".exe"):
            p = os.path.join(root, n)
            try:
                size = os.path.getsize(p)
            except OSError:
                continue
            if root == top:
                files.append(p)
            elif size > 20 << 20:
                deep.append((size, p))
files += [p for _, p in sorted(deep, reverse=True)[:3]]
pats = (b"DualSense", "DualSense".encode("utf-16-le"))
for p in files:
    try:
        d = open(p, "rb").read()
    except OSError:
        continue
    if any(x in d for x in pats):
        sys.exit(0)
sys.exit(1)' "$exe_dir" "${game_exe:-}" 2>>"$R/logs/steam-tool.log"; then D3D12METAL_PAD_XINPUT=0; fi
            [ -n "$ds_sig" ] && printf '%s\n%s\n' "$ds_sig" "$D3D12METAL_PAD_XINPUT" > "$ds_cache"
        fi
        echo "pads: $([ "$D3D12METAL_PAD_XINPUT" = 1 ] && echo 'XInput (game names no DualSense)' || echo 'raw HID (game knows the DualSense)') in $exe_dir" >> "$R/logs/steam-tool.log" 2>/dev/null
    fi
    if [ "${D3D12METAL_PAD_XINPUT:-0}" = 1 ]; then
        export PROTON_DISABLE_HIDRAW=1
    else
        export PROTON_DISABLE_HIDRAW=${PROTON_DISABLE_HIDRAW:-0}
    fi
    # DualSense USB + Bluetooth config (patches/dualsense/0001..0017, ported from MacGameFix):
    # write per-game tessera-pad.conf so both winebus.so and winecoreaudio.so pick up the same settings.
    if [ -z "${TESSERA_PAD_CONF:-}" ] && [ "${PROTON_DISABLE_HIDRAW:-0}" = 0 ]; then
        local pad_conf="$data/tessera-pad.conf"
        {
            [ "${D3D12METAL_PAD_BT_WIRED:-1}" = 1 ] && echo "bluetooth=wired"
            echo "motor_power=full"
            if [ "${D3D12METAL_PAD_DS4:-0}" = 1 ]; then
                echo "pad_as=dualshock4"
                echo "edge=edge"
            elif [ "${D3D12METAL_PAD_EDGE_AS_DS:-0}" = 1 ]; then
                echo "edge=dualsense"
            fi
            [ -n "${D3D12METAL_PAD_XINPUT_MODE:-}" ] && echo "xinput=$D3D12METAL_PAD_XINPUT_MODE"
            if [ -n "${D3D12METAL_PAD_HAPTICS_GAIN:-}" ]; then
                echo "haptics_gain_cable=$D3D12METAL_PAD_HAPTICS_GAIN"
                echo "haptics_gain_bluetooth=$D3D12METAL_PAD_HAPTICS_GAIN"
                echo "edge_haptics_gain_cable=$D3D12METAL_PAD_HAPTICS_GAIN"
                echo "edge_haptics_gain_bluetooth=$D3D12METAL_PAD_HAPTICS_GAIN"
            fi
            [ "${D3D12METAL_PAD_RUMBLE_HAPTICS:-0}" = 1 ] && echo "rumble=haptics"
            [ -n "${D3D12METAL_PAD_TRIGGER_R2:-}" ] && echo "trigger_r2=$D3D12METAL_PAD_TRIGGER_R2"
            [ -n "${D3D12METAL_PAD_TRIGGER_L2:-}" ] && echo "trigger_l2=$D3D12METAL_PAD_TRIGGER_L2"
        } > "$pad_conf"
        export TESSERA_PAD_CONF="$pad_conf"
    fi
}
