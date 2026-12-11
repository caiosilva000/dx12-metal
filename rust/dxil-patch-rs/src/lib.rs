//! C ABI for `dxil_seams.c`: drop-in replacements with the original names and signatures, generated
//! by rust-anything from `rust-anything.json`. All of the crate's `unsafe` code lives in this file.

pub mod port;

mod __rust_anything_c_abi {

    /// A `const` byte pointer and its length as a slice; empty for `NULL` or a zero length.
    pub(super) fn bytes<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
        if ptr.is_null() || len == 0 || len > isize::MAX as usize {
            return &[];
        }

        // SAFETY: the C API passes `len` readable bytes at `ptr` that stay valid for the call;
        // NULL and lengths above `isize::MAX` are handled above.
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }

    /// A writable byte pointer and its size as a slice; empty for `NULL` or a zero size.
    pub(super) fn bytes_mut<'a>(ptr: *mut u8, len: usize) -> &'a mut [u8] {
        if ptr.is_null() || len == 0 || len > isize::MAX as usize {
            return &mut [];
        }

        // SAFETY: the C API passes `len` writable bytes at `ptr`, used by nothing else during the
        // call; NULL and lengths above `isize::MAX` are handled above.
        unsafe { std::slice::from_raw_parts_mut(ptr, len) }
    }

    /// A pointer to one value as a reference; `None` for `NULL`.
    pub(super) fn out<'a, T>(ptr: *mut T) -> Option<&'a mut T> {
        // SAFETY: the C API passes NULL or a valid, aligned pointer used by nothing else
        // during the call.
        unsafe { ptr.as_mut() }
    }

    /// A C length as `usize`; a negative length is zero.
    pub(super) fn len<T: TryInto<usize>>(n: T) -> usize {
        n.try_into().unwrap_or(0)
    }
}

/// `int dxil_seam_uses_cull_distance(const uint8_t *code, size_t code_len)` (`dxil_seams.c:47`).
#[cfg(not(feature = "shadow"))]
// SAFETY: exported under the C name it replaces: link it instead of the original object.
#[unsafe(no_mangle)]
pub extern "C" fn dxil_seam_uses_cull_distance(
    code: *const u8,
    code_len: usize,
) -> std::ffi::c_int {
    port::dxil_seam_uses_cull_distance(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `dxil_seam_uses_cull_distance` as `rust_anything_dxil_seam_uses_cull_distance`, for shadow builds beside the original.
// SAFETY: a name no C code defines.
#[unsafe(no_mangle)]
pub extern "C" fn rust_anything_dxil_seam_uses_cull_distance(
    code: *const u8,
    code_len: usize,
) -> std::ffi::c_int {
    port::dxil_seam_uses_cull_distance(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `int dxil_seam_uses_i64_atomics(const uint8_t *code, size_t code_len)` (`dxil_seams.c:65`).
#[cfg(not(feature = "shadow"))]
// SAFETY: exported under the C name it replaces: link it instead of the original object.
#[unsafe(no_mangle)]
pub extern "C" fn dxil_seam_uses_i64_atomics(code: *const u8, code_len: usize) -> std::ffi::c_int {
    port::dxil_seam_uses_i64_atomics(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `dxil_seam_uses_i64_atomics` as `rust_anything_dxil_seam_uses_i64_atomics`, for shadow builds beside the original.
// SAFETY: a name no C code defines.
#[unsafe(no_mangle)]
pub extern "C" fn rust_anything_dxil_seam_uses_i64_atomics(
    code: *const u8,
    code_len: usize,
) -> std::ffi::c_int {
    port::dxil_seam_uses_i64_atomics(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `int dxil_seam_uses_tex_uav(const uint8_t *code, size_t code_len)` (`dxil_seams.c:77`).
#[cfg(not(feature = "shadow"))]
// SAFETY: exported under the C name it replaces: link it instead of the original object.
#[unsafe(no_mangle)]
pub extern "C" fn dxil_seam_uses_tex_uav(code: *const u8, code_len: usize) -> std::ffi::c_int {
    port::dxil_seam_uses_tex_uav(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `dxil_seam_uses_tex_uav` as `rust_anything_dxil_seam_uses_tex_uav`, for shadow builds beside the original.
// SAFETY: a name no C code defines.
#[unsafe(no_mangle)]
pub extern "C" fn rust_anything_dxil_seam_uses_tex_uav(
    code: *const u8,
    code_len: usize,
) -> std::ffi::c_int {
    port::dxil_seam_uses_tex_uav(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `int dxil_seam_uses_typed_buffers(const uint8_t *code, size_t code_len)` (`dxil_seams.c:108`).
#[cfg(not(feature = "shadow"))]
// SAFETY: exported under the C name it replaces: link it instead of the original object.
#[unsafe(no_mangle)]
pub extern "C" fn dxil_seam_uses_typed_buffers(
    code: *const u8,
    code_len: usize,
) -> std::ffi::c_int {
    port::dxil_seam_uses_typed_buffers(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `dxil_seam_uses_typed_buffers` as `rust_anything_dxil_seam_uses_typed_buffers`, for shadow builds beside the original.
// SAFETY: a name no C code defines.
#[unsafe(no_mangle)]
pub extern "C" fn rust_anything_dxil_seam_uses_typed_buffers(
    code: *const u8,
    code_len: usize,
) -> std::ffi::c_int {
    port::dxil_seam_uses_typed_buffers(crate::__rust_anything_c_abi::bytes(
        code.cast::<u8>(),
        crate::__rust_anything_c_abi::len(code_len),
    ))
}

/// `int dxil_seam_rewrite_cull(const uint8_t *ir, size_t ir_len, uint8_t *out, size_t out_len, size_t *written)` (`dxil_seams.c:195`).
#[cfg(not(feature = "shadow"))]
// SAFETY: exported under the C name it replaces: link it instead of the original object.
#[unsafe(no_mangle)]
pub extern "C" fn dxil_seam_rewrite_cull(
    ir: *const u8,
    ir_len: usize,
    out: *mut u8,
    out_len: usize,
    written: *mut usize,
) -> std::ffi::c_int {
    port::dxil_seam_rewrite_cull(
        crate::__rust_anything_c_abi::bytes(
            ir.cast::<u8>(),
            crate::__rust_anything_c_abi::len(ir_len),
        ),
        crate::__rust_anything_c_abi::bytes_mut(
            out.cast::<u8>(),
            crate::__rust_anything_c_abi::len(out_len),
        ),
        crate::__rust_anything_c_abi::out(written),
    )
}

/// `dxil_seam_rewrite_cull` as `rust_anything_dxil_seam_rewrite_cull`, for shadow builds beside the original.
// SAFETY: a name no C code defines.
#[unsafe(no_mangle)]
pub extern "C" fn rust_anything_dxil_seam_rewrite_cull(
    ir: *const u8,
    ir_len: usize,
    out: *mut u8,
    out_len: usize,
    written: *mut usize,
) -> std::ffi::c_int {
    port::dxil_seam_rewrite_cull(
        crate::__rust_anything_c_abi::bytes(
            ir.cast::<u8>(),
            crate::__rust_anything_c_abi::len(ir_len),
        ),
        crate::__rust_anything_c_abi::bytes_mut(
            out.cast::<u8>(),
            crate::__rust_anything_c_abi::len(out_len),
        ),
        crate::__rust_anything_c_abi::out(written),
    )
}

/// `int dxil_seam_rewrite_const_div(const uint8_t *ir, size_t ir_len, uint8_t *out, size_t out_len, size_t *written)` (`dxil_seams.c:260`).
#[cfg(not(feature = "shadow"))]
// SAFETY: exported under the C name it replaces: link it instead of the original object.
#[unsafe(no_mangle)]
pub extern "C" fn dxil_seam_rewrite_const_div(
    ir: *const u8,
    ir_len: usize,
    out: *mut u8,
    out_len: usize,
    written: *mut usize,
) -> std::ffi::c_int {
    port::dxil_seam_rewrite_const_div(
        crate::__rust_anything_c_abi::bytes(
            ir.cast::<u8>(),
            crate::__rust_anything_c_abi::len(ir_len),
        ),
        crate::__rust_anything_c_abi::bytes_mut(
            out.cast::<u8>(),
            crate::__rust_anything_c_abi::len(out_len),
        ),
        crate::__rust_anything_c_abi::out(written),
    )
}

/// `dxil_seam_rewrite_const_div` as `rust_anything_dxil_seam_rewrite_const_div`, for shadow builds beside the original.
// SAFETY: a name no C code defines.
#[unsafe(no_mangle)]
pub extern "C" fn rust_anything_dxil_seam_rewrite_const_div(
    ir: *const u8,
    ir_len: usize,
    out: *mut u8,
    out_len: usize,
    written: *mut usize,
) -> std::ffi::c_int {
    port::dxil_seam_rewrite_const_div(
        crate::__rust_anything_c_abi::bytes(
            ir.cast::<u8>(),
            crate::__rust_anything_c_abi::len(ir_len),
        ),
        crate::__rust_anything_c_abi::bytes_mut(
            out.cast::<u8>(),
            crate::__rust_anything_c_abi::len(out_len),
        ),
        crate::__rust_anything_c_abi::out(written),
    )
}

/// `int dxil_seam_rewrite_ps_returns(const uint8_t *ir, size_t ir_len, uint8_t *out, size_t out_len, size_t *written)` (`dxil_seams.c:458`).
#[cfg(not(feature = "shadow"))]
// SAFETY: exported under the C name it replaces: link it instead of the original object.
#[unsafe(no_mangle)]
pub extern "C" fn dxil_seam_rewrite_ps_returns(
    ir: *const u8,
    ir_len: usize,
    out: *mut u8,
    out_len: usize,
    written: *mut usize,
) -> std::ffi::c_int {
    port::dxil_seam_rewrite_ps_returns(
        crate::__rust_anything_c_abi::bytes(
            ir.cast::<u8>(),
            crate::__rust_anything_c_abi::len(ir_len),
        ),
        crate::__rust_anything_c_abi::bytes_mut(
            out.cast::<u8>(),
            crate::__rust_anything_c_abi::len(out_len),
        ),
        crate::__rust_anything_c_abi::out(written),
    )
}

/// `dxil_seam_rewrite_ps_returns` as `rust_anything_dxil_seam_rewrite_ps_returns`, for shadow builds beside the original.
// SAFETY: a name no C code defines.
#[unsafe(no_mangle)]
pub extern "C" fn rust_anything_dxil_seam_rewrite_ps_returns(
    ir: *const u8,
    ir_len: usize,
    out: *mut u8,
    out_len: usize,
    written: *mut usize,
) -> std::ffi::c_int {
    port::dxil_seam_rewrite_ps_returns(
        crate::__rust_anything_c_abi::bytes(
            ir.cast::<u8>(),
            crate::__rust_anything_c_abi::len(ir_len),
        ),
        crate::__rust_anything_c_abi::bytes_mut(
            out.cast::<u8>(),
            crate::__rust_anything_c_abi::len(out_len),
        ),
        crate::__rust_anything_c_abi::out(written),
    )
}
