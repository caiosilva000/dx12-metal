# DXM-SR v5: a small luma CNN that predicts a mu-law luma residual on top of the v4 landing output.
# usage: train5.py ARCH STEPS out.npz  (env TRAIN="pairs_dir:v4_dir,..." VAL="pairs_dir:v4_dir")
# Input  : mu-law luma of the MetalFX output, 22x22 halo for a 16x16 output (3 valid 3x3 layers).
# Output : dv added to the v4 output's mu-law luma; RGB scaled by the luma ratio (as the shader does).
# Loss   : MSE in sRGB-encoded RGB against the native frame (the PSNR metric of cleansr_eval).
import os, sys, glob, time
import numpy as np
import mlx.core as mx, mlx.nn as nn, mlx.optimizers as optim

LOG, INVLOG = 0.0813755, 12.288711
def load_ppm(p):
    d = open(p, 'rb').read(); parts = d.split(b'\n', 3); w, h = map(int, parts[1].split())
    return np.frombuffer(parts[3], np.uint8)[: w * h * 3].reshape(h, w, 3).astype(np.float32) / 255.0
def dec(v): return np.where(v <= .04045, v / 12.92, ((v + .055) / 1.055) ** 2.4).astype(np.float32)
def luma(rgb): return .25 * rgb[..., 0] + .5 * rgb[..., 1] + .25 * rgb[..., 2]
def mulaw(y): return np.log2(150 * np.maximum(y, 0) + 1) * LOG

def load_set(spec):
    out = []
    for part in spec.split(','):
        pd, vd = part.split(':')
        files = sorted(glob.glob(pd + '/*.mfx.ppm'))
        step = int(os.environ.get('EVERY_' + os.path.basename(pd), '1'))
        for mp in files[::step]:
            b = os.path.basename(mp)[:-8]
            m = dec(load_ppm(mp)); g = load_ppm(mp[:-8] + '.gt.ppm'); H, W, _ = m.shape
            v4 = np.fromfile(vd + '/' + b + '.out.f16', np.float16).reshape(H, W, 4)[..., :3].astype(np.float32)
            out.append((mulaw(luma(m)).astype(np.float16), np.maximum(v4, 0).astype(np.float16), (g * 255).astype(np.uint8)))
    return out

def lrelu(x): return mx.where(x >= 0, x, x * 0.125)
class Net(nn.Module):
    # arch: "full8" = 3x3 1->C, 3x3 C->C, 3x3 C->C, 1x1 C->1 ; "sepC" = 3x3 1->C, 2x [dw3x3 + pw CxC], 1x1 C->1
    def __init__(s, arch):
        super().__init__()
        s.arch = arch
        C = int(''.join(ch for ch in arch if ch.isdigit()))
        s.C = C
        s.c1 = nn.Conv2d(1, C, 3)
        if arch.startswith('full'):
            s.c2 = nn.Conv2d(C, C, 3); s.c3 = nn.Conv2d(C, C, 3)
        else:
            s.d2 = nn.Conv2d(C, C, 3, groups=C); s.p2 = nn.Conv2d(C, C, 1)
            s.d3 = nn.Conv2d(C, C, 3, groups=C); s.p3 = nn.Conv2d(C, C, 1)
        s.head = nn.Conv2d(C, 1, 1)
        s.head.weight = s.head.weight * 0.05; s.head.bias = mx.zeros_like(s.head.bias)
    def __call__(s, y):  # y: N,H,W,1 -> dv: N,H-6,W-6,1
        x = lrelu(s.c1(y))
        if s.arch.startswith('full'):
            x = lrelu(s.c2(x)); x = lrelu(s.c3(x))
        else:
            x = lrelu(s.p2(s.d2(x))); x = lrelu(s.p3(s.d3(x)))
        return s.head(x)

def apply(dv, v4):  # dv N,h,w,1 ; v4 N,h,w,3 linear -> sRGB-encoded
    y4 = .25 * v4[..., 0:1] + .5 * v4[..., 1:2] + .25 * v4[..., 2:3]
    vn = mx.log2(150 * y4 + 1) * LOG + dv
    yn = (mx.exp(vn * (INVLOG * 0.6931472)) - 1) / 150
    rgb = mx.clip(v4 * (yn / mx.maximum(y4, 1e-5)), 0, 1)
    return mx.where(rgb <= .0031308, rgb * 12.92, 1.055 * mx.power(mx.maximum(rgb, 1e-8), 1 / 2.4) - .055)

def batch(data, rng, n, P):
    ys, vs, gs = [], [], []
    for _ in range(n):
        y, v4, g = data[rng.integers(len(data))]; H, W = y.shape
        r = rng.integers(0, H - P - 6); c = rng.integers(0, W - P - 6)
        ys.append(y[r:r + P + 6, c:c + P + 6, None]); vs.append(v4[r + 3:r + 3 + P, c + 3:c + 3 + P]); gs.append(g[r + 3:r + 3 + P, c + 3:c + 3 + P])
    return (mx.array(np.stack(ys).astype(np.float32)), mx.array(np.stack(vs).astype(np.float32)),
            mx.array(np.stack(gs).astype(np.float32) / 255))

def psnr_full(net, data):
    se = n = se0 = 0.0
    for y, v4, g in data:
        y = y.astype(np.float32); v4 = v4.astype(np.float32); g = g.astype(np.float32) / 255
        dv = net(mx.array(np.pad(y, 3, mode='edge')[None, :, :, None]))
        o = np.array(apply(dv, mx.array(v4[None])))[0]
        o8 = np.round(o * 255) / 255
        v8 = np.round(np.array(apply(mx.zeros_like(dv), mx.array(v4[None])))[0] * 255) / 255
        se += float(((o8 - g) ** 2).sum()); se0 += float(((v8 - g) ** 2).sum()); n += g.size
    return 10 * np.log10(1 / (se / n)), 10 * np.log10(1 / (se0 / n))

if __name__ == '__main__':
    arch, steps, outp = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    tr = load_set(os.environ['TRAIN']); va = load_set(os.environ['VAL'])
    print(arch, len(tr), 'train', len(va), 'val', flush=True)
    mx.random.seed(1); net = Net(arch); mx.eval(net.parameters())
    sched = optim.cosine_decay(2e-3, steps, 1e-5)
    opt = optim.Adam(learning_rate=sched)
    def loss_fn(m, y, v4, g): return mx.mean((apply(m(y), v4) - g) ** 2)
    step = nn.value_and_grad(net, loss_fn)
    rng = np.random.default_rng(0); t0 = time.time(); acc = 0
    for it in range(1, steps + 1):
        y, v4, g = batch(tr, rng, 32, 64)
        l, gr = step(net, y, v4, g); opt.update(net, gr); mx.eval(net.parameters(), opt.state); acc += l.item()
        if it % int(os.environ.get('EVAL', '1000')) == 0 or it == steps:
            p, p0 = psnr_full(net, va)
            print(f'{it} loss {acc / 1000:.6f} val {p:.3f} dB (v4 {p0:.3f}, {p - p0:+.3f}) {time.time() - t0:.0f}s', flush=True); acc = 0
    flat = dict((k.replace('.', '_'), np.array(v)) for k, v in nn.utils.tree_flatten(net.parameters()))
    np.savez(outp, arch=arch, **flat)
