# export5.py w.npz out.bin : sep8 weights -> DxmV5W (fp16) layout
import sys, numpy as np
z = dict(np.load(sys.argv[1])); out = []
if 'dw_0_weight' in z:  # train5.py's current naming (dw/pw block lists)
    for a, b in (('d2', 'dw_0'), ('p2', 'pw_0'), ('d3', 'dw_1'), ('p3', 'pw_1')):
        z[a + '_weight'] = z[b + '_weight']; z[a + '_bias'] = z[b + '_bias']
def taps(w):  # (8,3,3,1) -> [9][2] half4
    for k in range(9):
        ky, kx = divmod(k, 3); v = w[:, ky, kx, 0]; out.extend(v[:4]); out.extend(v[4:])
def vec(b): out.extend(b[:4]); out.extend(b[4:])
def pw(w):  # (8,1,1,8): [o][lo/hi over i]
    for o in range(8): v = w[o, 0, 0, :]; out.extend(v[:4]); out.extend(v[4:])
taps(z['c1_weight']); vec(z['c1_bias']); taps(z['d2_weight']); vec(z['d2_bias']); pw(z['p2_weight']); vec(z['p2_bias'])
taps(z['d3_weight']); vec(z['d3_bias']); pw(z['p3_weight']); vec(z['p3_bias'])
vec(z['head_weight'][0, 0, 0, :]); out.append(z['head_bias'][0]); out.extend([0, 0, 0])
a = np.array(out, np.float16); a.tofile(sys.argv[2]); print(len(a), 'halves', a.nbytes, 'bytes')
