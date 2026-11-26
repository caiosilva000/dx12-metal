// M3 formats test, part 9: a texture written by one compute shader (part 7's uavtex) and read by
// another with Load, as UE's TSR does with its R11G11B10 history.
Texture2D<float3> t : register(t0);
RWStructuredBuffer<float4> o : register(u0);

[numthreads(8, 8, 1)]
void cs_main(uint2 id : SV_DispatchThreadID) { o[id.y * 8 + id.x] = float4(t.Load(int3(id, 0)), 1); }
