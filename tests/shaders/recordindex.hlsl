// Unreal 5.4's Nanite compute materials: one indirect dispatch per shading bin, the bin given as a root
// constant in space 3 (UERootConstants.RecordIndex). Each thread adds 1 to its record's counter.
struct FUERootConstants { uint RecordIndex; uint3 PassData; };
ConstantBuffer<FUERootConstants> UERootConstants : register(b0, space3);
RWByteAddressBuffer Counts : register(u0);

[numthreads(64, 1, 1)]
void cs_main(uint tid : SV_GroupIndex, uint3 gid : SV_GroupID) {
  Counts.InterlockedAdd(UERootConstants.RecordIndex * 4, 1 + UERootConstants.PassData.y);
}
