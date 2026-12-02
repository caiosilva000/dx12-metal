# export6.py w.npz out.bin : sep8[xL][m] weights -> DxmV6W (fp16):
# c1[9][2] (luma taps), c1m[9][2] (motion taps, zero without m), c1b[2], L x {dw[9][2], dwb[2], pw[8][2], pwb[2]}, hw[2], hb, pad[3]
import sys, numpy as np
z = np.load(sys.argv[1]); out = []
def taps(w, ch=0):  # (8,3,3,nin) -> [9][2] half4
    for k in range(9):
        ky, kx = divmod(k, 3); v = w[:, ky, kx, ch]; out.extend(v[:4]); out.extend(v[4:])
def vec(b): out.extend(b[:4]); out.extend(b[4:])
def pw(w):  # (8,1,1,8): [o][lo/hi over i]
    for o in range(8): v = w[o, 0, 0, :]; out.extend(v[:4]); out.extend(v[4:])
c1 = z['c1_weight']; taps(c1, 0)
if c1.shape[3] > 1: taps(c1, 1)
else: out.extend([0] * 72)
vec(z['c1_bias'])
L = 0
while f'dw_{L}_weight' in z:
    taps(z[f'dw_{L}_weight']); vec(z[f'dw_{L}_bias']); pw(z[f'pw_{L}_weight']); vec(z[f'pw_{L}_bias']); L += 1
vec(z['head_weight'][0, 0, 0, :]); out.append(z['head_bias'][0]); out.extend([0, 0, 0])
a = np.array(out, np.float16); a.tofile(sys.argv[2]); print(L, 'blocks', len(a), 'halves', a.nbytes, 'bytes')
