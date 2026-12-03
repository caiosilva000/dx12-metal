# SPAN (Wan et al. 2024) as a single-frame 2x upscaler, compared with MetalFX's temporal upscale at 50 %.
# usage: span_sisr.py C L STEPS  (env TRAIN="dir,dir" of NNN.gt.ppm, VAL="pairs dir with NNN.gt.ppm + NNN.mfx.ppm at 50 %")
# Input: the native frame point-sampled at every 2nd pixel (what the game renders at 50 %, no temporal accumulation).
# Net: conv3x3 3->C, L SPAB blocks (3 conv3x3 + SiLU, (out3 + x) * (sigmoid(out3) - 0.5)), conv3x3 C->12, PixelShuffle 2,
# plus a bilinear upsample of the input (global skip). Loss MSE in sRGB.
import os, sys, glob, time
import numpy as np
import mlx.core as mx, mlx.nn as nn, mlx.optimizers as optim

def load_ppm(p):
    d = open(p, 'rb').read(); parts = d.split(b'\n', 3); w, h = map(int, parts[1].split())
    return np.frombuffer(parts[3], np.uint8)[: w * h * 3].reshape(h, w, 3)

class SPAN(nn.Module):
    def __init__(s, C, L):
        super().__init__()
        s.head = nn.Conv2d(3, C, 3, padding=1)
        s.blocks = [[nn.Conv2d(C, C, 3, padding=1) for _ in range(3)] for _ in range(L)]
        s.tail = nn.Conv2d(C, 12, 3, padding=1)
        s.tail.weight = s.tail.weight * 0.1
        s.up = nn.Upsample(scale_factor=2, mode='linear', align_corners=False)
    def __call__(s, x):  # N,h,w,3 -> N,2h,2w,3
        f0 = f = s.head(x)
        for a, b, c in s.blocks:
            o = c(nn.silu(b(nn.silu(a(f))))); f = (o + f) * (mx.sigmoid(o) - 0.5)
        r = s.tail(f + f0); N, h, w, _ = r.shape
        r = r.reshape(N, h, w, 2, 2, 3).transpose(0, 1, 3, 2, 4, 5).reshape(N, 2 * h, 2 * w, 3)
        return s.up(x) + r

def psnr(a, b): return 10 * np.log10(1 / np.mean((a - b) ** 2))

if __name__ == '__main__':
    C, L, steps = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    tr = [load_ppm(p) for d in os.environ['TRAIN'].split(',') for p in sorted(glob.glob(d + '/*.gt.ppm'))]
    vd = os.environ['VAL']; va = [(load_ppm(p), load_ppm(p[:-7] + '.mfx.ppm')) for p in sorted(glob.glob(vd + '/*.gt.ppm'))]
    mx.random.seed(1); net = SPAN(C, L); mx.eval(net.parameters())
    nparam = sum(v.size for _, v in nn.utils.tree_flatten(net.parameters()))
    print(f'SPAN C={C} L={L}: {nparam} params, ~{nparam} MAC per low-res pixel, {len(tr)} train {len(va)} val', flush=True)
    opt = optim.Adam(learning_rate=optim.cosine_decay(1e-3, steps, 1e-5))
    def loss_fn(m, x, g): return mx.mean((m(x) - g) ** 2)
    step = nn.value_and_grad(net, loss_fn); rng = np.random.default_rng(0); t0 = time.time(); acc = 0
    P = 48
    for it in range(1, steps + 1):
        xs, gs = [], []
        for _ in range(16):
            g = tr[rng.integers(len(tr))]; H, W = g.shape[:2]
            r = 2 * rng.integers(0, (H - 2 * P) // 2); c = 2 * rng.integers(0, (W - 2 * P) // 2)
            gg = g[r:r + 2 * P, c:c + 2 * P]
            if rng.random() < .5: gg = gg[:, ::-1]
            gs.append(gg); xs.append(gg[::2, ::2])
        x = mx.array(np.stack(xs).astype(np.float32) / 255); gt = mx.array(np.stack(gs).astype(np.float32) / 255)
        l, gr = step(net, x, gt); opt.update(net, gr); mx.eval(net.parameters(), opt.state); acc += l.item()
        if it % 1000 == 0 or it == steps:
            print(f'{it} loss {acc / 1000:.6f} {time.time() - t0:.0f}s', flush=True); acc = 0
    ps, pm, pb = [], [], []
    for g, m in va:
        H = g.shape[0] // 2 * 2; g = g[:H].astype(np.float32) / 255; m = m[:H].astype(np.float32) / 255
        x = mx.array(g[None, ::2, ::2])
        o = np.round(np.clip(np.array(net(x))[0], 0, 1) * 255) / 255
        b = np.round(np.clip(np.array(net.up(x))[0], 0, 1) * 255) / 255
        ps.append(psnr(o, g)); pm.append(psnr(m, g)); pb.append(psnr(b, g))
    # GPU time of one 864x558 frame in MLX (fp16 weights and activations)
    net.set_dtype(mx.float16); x = mx.array(va[0][0][None, :1116:2, ::2].astype(np.float16) / 255)
    for _ in range(3): mx.eval(net(x))
    t = time.time(); [mx.eval(net(x)) for _ in range(10)]; ms = (time.time() - t) * 100
    print(f'VAL SPAN C={C} L={L}: {np.mean(ps):.2f} dB | MetalFX 50 % {np.mean(pm):.2f} dB | bilinear {np.mean(pb):.2f} dB | MLX fp16 {ms:.1f} ms/frame', flush=True)
    np.savez(os.environ.get('OUT', '/tmp/span.npz'), **dict((k.replace('.', '_'), np.array(v.astype(mx.float32))) for k, v in nn.utils.tree_flatten(net.parameters())))
