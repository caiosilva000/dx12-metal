// M3 indirect: tile classification as Cyberpunk 2077's post-process does it. Mode 0 resets the
// dispatch arguments in a typed RWBuffer<uint> (R32_UINT view of the argument buffer), mode 1
// counts tiles with InterlockedAdd on it (class A: args[0], class B: args[3]), mode 2 is the
// indirect worker: one thread group per counted tile marks out[group].
cbuffer P : register(b0) { uint mode; uint marker; };
RWBuffer<uint> args : register(u0);
RWStructuredBuffer<uint> out_ : register(u1);

[numthreads(64, 1, 1)]
void cs_main(uint tid : SV_DispatchThreadID, uint gid : SV_GroupID) {
  if (mode == 0) {
    if (tid < 6) args[tid] = (tid % 3) == 0 ? 0u : 1u;
  } else if (mode == 1) {
    if (tid < 100) InterlockedAdd(args[0], 1);
    else if (tid < 130) InterlockedAdd(args[3], 1);
  } else {
    if (tid % 64 == 0) out_[gid] = marker;
  }
}
