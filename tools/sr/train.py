# Train a small residual conv refiner: (downscaled to SCALE then bilinear-upscaled frame) -> native frame.
# Same layout as tests/bench/ane/mkmodel.py "big": 3->32 (3x3), 3x [32->32 3x3], 32->3 (3x3), LeakyReLU 0.1, + input.
import sys, glob, time, struct, json
import numpy as np
import mlx.core as mx, mlx.nn as nn, mlx.optimizers as optim
SCALE = float(sys.argv[2]) if len(sys.argv) > 2 else 0.588
def load_ppm(p):
    d = open(p, 'rb').read(); parts = d.split(b'\n', 3); w, h = map(int, parts[1].split()); 
    return np.frombuffer(parts[3], np.uint8)[: w * h * 3].reshape(h, w, 3).astype(np.float32) / 255.0
def resize(img, h, w):  # bilinear, align-corners=False
    H, W, _ = img.shape
    ys = (np.arange(h) + .5) * H / h - .5; xs = (np.arange(w) + .5) * W / w - .5
    y0 = np.clip(np.floor(ys).astype(int), 0, H - 1); x0 = np.clip(np.floor(xs).astype(int), 0, W - 1)
    y1 = np.clip(y0 + 1, 0, H - 1); x1 = np.clip(x0 + 1, 0, W - 1)
    fy = np.clip(ys - y0, 0, 1)[:, None, None]; fx = np.clip(xs - x0, 0, 1)[None, :, None]
    a = img[y0][:, x0]; b = img[y0][:, x1]; c = img[y1][:, x0]; d = img[y1][:, x1]
    return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
def area_down(img, h, w):  # box-ish: blur then bilinear
    k = max(1, int(round(1 / SCALE)))
    if k > 1:
        pad = np.pad(img, ((1, 1), (1, 1), (0, 0)), mode='edge')
        img = (pad[:-2, :-2] + pad[:-2, 1:-1] + pad[:-2, 2:] + pad[1:-1, :-2] + pad[1:-1, 1:-1] + pad[1:-1, 2:] + pad[2:, :-2] + pad[2:, 1:-1] + pad[2:, 2:]) / 9
    return resize(img, h, w)
class Net(nn.Module):
    def __init__(s):
        super().__init__()
        s.c = [nn.Conv2d(3, 32, 3, padding=1)] + [nn.Conv2d(32, 32, 3, padding=1) for _ in range(3)] + [nn.Conv2d(32, 3, 3, padding=1)]
    def __call__(s, x):
        y = x
        for i, c in enumerate(s.c):
            y = c(y)
            if i < len(s.c) - 1: y = nn.leaky_relu(y, 0.1)
        return x + y
if __name__ == '__main__':
    files = sorted(glob.glob(sys.argv[1] + '/*_full.ppm'))
    print(len(files), 'frames'); gts = [load_ppm(f) for f in files]
    ins = []
    for g in gts:
        H, W, _ = g.shape; lo = area_down(g, int(H * SCALE), int(W * SCALE)); up = resize(lo, H, W)
        # closer to a temporal upscaler's output than plain bilinear: sharpened (random amount) plus faint grain
        pad = np.pad(up, ((1, 1), (1, 1), (0, 0)), mode='edge')
        blur = (pad[:-2, 1:-1] + pad[2:, 1:-1] + pad[1:-1, :-2] + pad[1:-1, 2:] + 4 * pad[1:-1, 1:-1]) / 8
        amt = np.random.default_rng(len(ins)).uniform(0.3, 1.0)
        up = np.clip(up + amt * (up - blur), 0, 1) + np.random.default_rng(len(ins) + 99).normal(0, 0.008, up.shape).astype(np.float32)
        ins.append(up.astype(np.float32))
    val = [i for i in range(len(gts)) if i % 8 == 7]; tr = [i for i in range(len(gts)) if i % 8 != 7]
    net = Net(); mx.eval(net.parameters())
    opt = optim.Adam(learning_rate=float(sys.argv[3]) if len(sys.argv) > 3 else 1e-3)
    def loss_fn(m, x, y): return mx.mean(mx.abs(m(x) - y))
    step = nn.value_and_grad(net, loss_fn)
    P, B, rng = 96, 16, np.random.default_rng(1)
    def batch(idx):
        xs, ys = [], []
        for _ in range(B):
            i = idx[rng.integers(len(idx))]; H, W, _ = gts[i].shape; y0 = rng.integers(H - P); x0 = rng.integers(W - P)
            xs.append(ins[i][y0:y0 + P, x0:x0 + P]); ys.append(gts[i][y0:y0 + P, x0:x0 + P])
        return mx.array(np.stack(xs)), mx.array(np.stack(ys))
    steps = int(sys.argv[4]) if len(sys.argv) > 4 else 3000; t0 = time.time()
    base = np.mean([np.mean(np.abs(ins[i] - gts[i])) for i in val])
    for it in range(steps):
        x, y = batch(tr); l, g = step(net, x, y); opt.update(net, g); mx.eval(net.parameters(), opt.state)
        if it % 500 == 0 or it == steps - 1:
            v = np.mean([float(loss_fn(net, mx.array(ins[i][None, 200:712, 300:1324]), mx.array(gts[i][None, 200:712, 300:1324]))) for i in val])
            print(f'step {it} train {float(l):.4f} val L1 {v:.4f} (bilinear {base:.4f}) {time.time() - t0:.0f}s', flush=True)
    w = {f'c{i}': (np.array(c.weight), np.array(c.bias)) for i, c in enumerate(net.c)}
    np.savez(sys.argv[1] + '/../' + (sys.argv[5] if len(sys.argv) > 5 else 'sr_weights.npz'), **{k + '_w': v[0] for k, v in w.items()}, **{k + '_b': v[1] for k, v in w.items()})
    print('saved')
