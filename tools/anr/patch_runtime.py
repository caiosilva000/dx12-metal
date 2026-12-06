# Patch a prepared ANR FG-V.B20 runtime with our kernels:  python3 tools/anr/patch_runtime.py SRC DST
# - a runtime prepared with a kernels.metallib (no `xcrun metal` here: an empty one) is switched to JIT sources
# - conv_mf.slang:conv_packed_m1 (k0) is replaced by k0_conv.metal (simdgroup matrices, threads 32x8)
# - manifest sizes/sha256 are recomputed
import hashlib, json, os, shutil, sys

src, dst = sys.argv[1], sys.argv[2]
here = os.path.dirname(os.path.abspath(__file__))
if os.path.abspath(src) != os.path.abspath(dst):
    shutil.rmtree(dst, ignore_errors=True)
    shutil.copytree(src, dst)
m = json.load(open(dst + "/manifest.json"))
if "metallib" in m:
    m.pop("metallib")
    m["files"].pop("kernels.metallib", None)
    if os.path.exists(dst + "/kernels.metallib"):
        os.remove(dst + "/kernels.metallib")
    for v in m["kernels"].values():
        v["source"] = "kernels/%s.metal" % v["entry"]
        assert os.path.exists(dst + "/" + v["source"]), v["source"]
repl = {"conv_mf.slang:conv_packed_m1": ("k0_conv.metal", [32, 8, 1])}
for kname, (f, _) in repl.items():
    shutil.copy(os.path.join(here, f), dst + "/" + m["kernels"][kname]["source"])
for enc in m["encodings"].values():
    p = json.load(open(dst + "/" + enc["program"]))
    n = 0
    for v in p["variants"]:
        for arr in v["stages"].values():
            for s in arr:
                if s["kernel"] in repl:
                    s["threads"] = repl[s["kernel"]][1]
                    n += 1
    assert n, enc["program"]
    json.dump(p, open(dst + "/" + enc["program"], "w"))
for f in m["files"]:
    b = open(dst + "/" + f, "rb").read()
    m["files"][f] = {"bytes": len(b), "sha256": hashlib.sha256(b).hexdigest()}
json.dump(m, open(dst + "/manifest.json", "w"), indent=2)
print("patched", dst)
