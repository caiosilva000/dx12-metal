// d3d12mtl — SPDX-License-Identifier: LGPL-2.1-or-later
//
// MTLPixelFormat raw values, usable on the PE side without Metal headers. The backend
// static_asserts every value against <Metal/MTLPixelFormat.h> (backend.mm), so a wrong number
// fails the build instead of producing a wrong texture.
#pragma once
#include <cstdint>

namespace d3d12mtl::mtlfmt {
constexpr uint32_t Invalid = 0;
constexpr uint32_t R8Unorm = 10;
constexpr uint32_t R8Uint = 13;
constexpr uint32_t R16Float = 25;
constexpr uint32_t RG8Unorm = 30;
constexpr uint32_t R32Uint = 53;
constexpr uint32_t R32Float = 55;
constexpr uint32_t RG16Float = 65;
constexpr uint32_t RGBA8Unorm = 70;
constexpr uint32_t RGBA8Unorm_sRGB = 71;
constexpr uint32_t RGBA8Uint = 73;
constexpr uint32_t BGRA8Unorm = 80;
constexpr uint32_t BGRA8Unorm_sRGB = 81;
constexpr uint32_t RGB10A2Unorm = 90;
constexpr uint32_t RG11B10Float = 92;
constexpr uint32_t RG32Float = 105;
constexpr uint32_t RGBA16Float = 115;
constexpr uint32_t RGBA32Float = 125;
constexpr uint32_t Depth16Unorm = 250;
constexpr uint32_t Depth32Float = 252;
constexpr uint32_t Depth32Float_Stencil8 = 260;
} // namespace d3d12mtl::mtlfmt

// MTLVertexFormat raw values (asserted in backend.mm).
namespace d3d12mtl::mtlvtx {
constexpr uint32_t Invalid = 0, UChar4 = 3, UChar2Normalized = 7, UChar4Normalized = 9, UShort2Normalized = 19,
                   UShort4Normalized = 21, Short2Normalized = 22, Short4Normalized = 24, Half2 = 25, Half4 = 27,
                   Float = 28, Float2 = 29, Float3 = 30, Float4 = 31, Int = 32, Int2 = 33, Int3 = 34, Int4 = 35,
                   UInt = 36, UInt2 = 37, UInt3 = 38, UInt4 = 39, UInt1010102Normalized = 41,
                   UChar4Normalized_BGRA = 42, Half = 53, FloatRG11B10 = 54;
} // namespace d3d12mtl::mtlvtx

// MTLTextureType raw values (asserted in backend.mm).
namespace d3d12mtl::mtltex {
constexpr uint32_t Type1D = 0, Type1DArray = 1, Type2D = 2, Type2DArray = 3, Type2DMultisample = 4, TypeCube = 5,
                   TypeCubeArray = 6, Type3D = 7, Type2DMultisampleArray = 8;
} // namespace d3d12mtl::mtltex
