# A/B of two ANR runtimes on the same synthetic frames (tests/bench/anr_bench.mm):
#   mkdir -p A B
#   ANR_DUMP_BUFFERS=1 ANR_AB_DUMP=A FSR4_ANR_RUNTIME=<original> build/anr_bench 2 20
#   ANR_DUMP_BUFFERS=1 ANR_AB_DUMP=B FSR4_ANR_RUNTIME=<patched>  build/anr_bench 2 20
#   python3 tools/anr/ab.py A B [float32|float16]   -> per buffer: bytes differing, max / mean abs diff, worst offset
import array, math, os, sys

a, b = sys.argv[1], sys.argv[2]
code = "e" if len(sys.argv) > 3 and sys.argv[3] == "float16" else "f"
worst = 0.0
for f in sorted(os.listdir(a)):
    if not os.path.exists(os.path.join(b, f)):
        print(f, "missing in B"); continue
    x = open(os.path.join(a, f), "rb").read(); y = open(os.path.join(b, f), "rb").read()
    if len(x) != len(y):
        print(f, "size differs", len(x), len(y)); continue
    if x == y:
        continue
    nb = sum(1 for p, q in zip(x, y) if p != q)
    sz = array.array(code).itemsize
    n = len(x) // sz * sz
    xf = array.array(code); xf.frombytes(x[:n]); yf = array.array(code); yf.frombytes(y[:n])
    mx = 0.0; sm = 0.0; cnt = 0; at = 0
    for i, (p, q) in enumerate(zip(xf, yf)):
        if math.isfinite(p) and math.isfinite(q):
            d = abs(p - q); sm += d; cnt += 1
            if d > mx: mx, at = d, i
    worst = max(worst, mx)
    print("%s: %d/%d bytes differ, max %.6g mean %.3g (as %s, worst at element %d)" %
          (f, nb, len(x), mx, sm / max(cnt, 1), "float16" if code == "e" else "float32", at))
print("identical buffers omitted; worst max abs diff %.6g" % worst)
