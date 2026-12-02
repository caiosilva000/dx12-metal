# mkmotion.py <native dir> <out dir> <seed> : one moving-camera MetalFX pair per *_full.ppm (mfxpairs2),
# random pan (1..16 native px/frame, any direction) or zoom (0.5..2 %/frame + small pan), 8/16/32 frames.
import sys, glob, os, subprocess, numpy as np
src, out, seed = sys.argv[1], sys.argv[2], int(sys.argv[3]); os.makedirs(out, exist_ok=True)
rng = np.random.default_rng(seed); K = os.path.dirname(os.path.abspath(__file__))
for i, f in enumerate(sorted(glob.glob(os.path.abspath(src) + '/*_full.ppm'))):
    N = int(rng.choice([8, 16, 32]))
    if rng.random() < 0.3:
        N = 32; args = ['pan', '0', '0']                      # static camera
    elif rng.random() < 0.7:
        v = float(rng.choice([1, 2, 4, 8, 16])) * float(rng.uniform(0.7, 1.3)); a = rng.uniform(0, 2 * np.pi)
        args = ['pan', f'{v * np.cos(a):.3f}', f'{v * np.sin(a) * 0.4:.3f}']   # mostly horizontal turns
    else:
        args = ['zoom', f'{rng.choice([0.5, 1, 2]):.2f}', f'{rng.uniform(-2, 2):.3f}']
    N = min(N, 16) if args[1] != '0' and args[0] == 'pan' and abs(float(args[1])) > 6 else N   # keep a usable crop
    subprocess.run([K + '/mfxpairs2', f, f'{out}/{i:03d}', '0.588', str(N)] + args, check=True)
