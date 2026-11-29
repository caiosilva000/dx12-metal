#!/usr/bin/env python3
"""Draws docs/img/gpu_time.svg: GPU time per frame as one 100 % stacked bar per view, with a legend
(ms and share). Edit the numbers below and rerun: python3 tools/gpu_time_chart.py"""
VIEWS = [
    ("Light view: 28 ms per frame (~36 fps)", [
        ("Base pass (G-buffer)", 11.5), ("Translucency, scene-colour copies", 3.8), ("Depth pre-pass", 3.5),
        ("Translucency lighting volume", 3.0), ("Lighting channels, stencil copies", 2.5),
        ("Screen-space GI", 2.5), ("Shadows, post, MetalFX, rest", 1.2)]),
    ("Busy greenhouse view: 77 ms per frame (~13 fps)", [
        ("Base pass (2,100-2,700 draws per submit)", 46.4), ("Translucency, lighting volume", 6.5),
        ("Everything else", 24.0)]),
]
COLORS = ["#4C78A8", "#F58518", "#54A24B", "#E45756", "#72B7B2", "#B279A2", "#9D755D"]
W, X0, BAR_W, BAR_H = 640, 24, 592, 52
out, y = [], 20
for title, parts in VIEWS:
    total = sum(v for _, v in parts)
    out.append(f'<text x="{X0}" y="{y + 18}" class="t">{title}</text>')
    y += 34
    x = X0
    for i, (name, v) in enumerate(parts):
        w = BAR_W * v / total
        out.append(f'<rect x="{x:.1f}" y="{y}" width="{w:.1f}" height="{BAR_H}" fill="{COLORS[i]}"/>')
        if w > 44:
            out.append(f'<text x="{x + w / 2:.1f}" y="{y + BAR_H / 2 + 5}" class="in">{100 * v / total:.0f}%</text>')
        x += w
    y += BAR_H + 4
    for t in range(0, int(total) + 1, 5 if total < 40 else 10):  # time axis in ms
        tx = X0 + BAR_W * t / total
        out.append(f'<line x1="{tx:.1f}" y1="{y}" x2="{tx:.1f}" y2="{y + 5}" class="ax"/>')
        out.append(f'<text x="{tx:.1f}" y="{y + 17}" class="tick">{t} ms</text>')
    y += 30
    for i, (name, v) in enumerate(parts):  # legend, two columns
        lx, ly = X0, y + i * 28
        out.append(f'<rect x="{lx}" y="{ly}" width="18" height="18" rx="3" fill="{COLORS[i]}"/>')
        out.append(f'<text x="{lx + 28}" y="{ly + 15}" class="lg">{name}: <tspan class="b">{v:g} ms</tspan>'
                   f' ({100 * v / total:.0f}%)</text>')
    y += len(parts) * 28 + 24
H = y
svg = f'''<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" font-family="-apple-system, Segoe UI, Helvetica, Arial, sans-serif">
<style>.t{{font-size:20px;font-weight:600;fill:#1f2328}} .in{{font-size:17px;font-weight:600;fill:#fff;text-anchor:middle}}
.tick{{font-size:13px;fill:#59636e;text-anchor:middle}} .ax{{stroke:#8c959f}} .lg{{font-size:16px;fill:#1f2328}} .b{{font-weight:600}}</style>
<rect width="{W}" height="{H}" rx="10" fill="#f6f8fa"/>
{chr(10).join(out)}
</svg>
'''
open("docs/img/gpu_time.svg", "w").write(svg)
print("docs/img/gpu_time.svg", W, "x", H)
