//! Shared cross-platform Direct Share core engine (`DS1`).
//!
//! Independent of OS, CPU architecture, UI framework, and underlying transport.

pub mod capability_cache;
pub mod chunking;
pub mod compression;
pub mod crypto;
pub mod error;
pub mod integrity;
pub mod protocol;
pub mod scheduler;
pub mod schema;
pub mod state;
pub mod telemetry;

pub use error::{DirectShareError, ErrorCode};
pub use protocol::{Frame, FrameType, MAX_FRAME_PAYLOAD, PROTOCOL_VERSION};
pub use schema::{
    CapabilityStatus, DeviceProfile, DiscoveryBeacon, OperatingSystem, QrSessionDescriptor,
    TransportKind,
};
pub use state::TransferState;

/// C-FFI: returns recommended compression mode (`0 = None`, `1 = Lz4`, `2 = Zstd`).
#[no_mangle]
pub unsafe extern "C" fn ds_select_compression(
    name_ptr: *const u8,
    name_len: usize,
    logical_cores: u32,
    est_throughput_mbps: f64,
) -> u8 {
    if name_ptr.is_null() || name_len == 0 {
        return compression::CompressionMode::None as u8;
    }
    let slice = std::slice::from_raw_parts(name_ptr, name_len);
    let name = std::str::from_utf8(slice).unwrap_or("");
    compression::select_compression(name, logical_cores as usize, est_throughput_mbps) as u8
}

/// C-FFI: fast sampled compressibility probe (`1` = likely compressible, `0` = skip).
#[no_mangle]
pub unsafe extern "C" fn ds_is_compressible_sample(ptr: *const u8, len: usize) -> i32 {
    if ptr.is_null() || len < 256 {
        return 0;
    }
    let slice = std::slice::from_raw_parts(ptr, len);
    if compression::is_likely_compressible(slice) { 1 } else { 0 }
}

/// C-FFI: compresses `in_ptr[..in_len]` with zero-dep pure-Rust LZ4 block codec directly
/// into `out_ptr[..out_cap]` with zero heap allocation and early bail-out when savings < 6%.
/// Returns compressed byte count (`>= 0`), or `-1` on invalid args / `-2` if output doesn't beat input.
#[no_mangle]
pub unsafe extern "C" fn ds_lz4_compress(
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
) -> i64 {
    if in_ptr.is_null() || out_ptr.is_null() || in_len == 0 {
        return -1;
    }
    let input = std::slice::from_raw_parts(in_ptr, in_len);
    if !compression::is_likely_compressible(input) {
        return -2;
    }
    // Enforce >= 6% savings right inside the compressor for immediate early abort.
    let budget = out_cap.min(in_len.saturating_mul(94) / 100);
    if budget == 0 {
        return -2;
    }
    let out = std::slice::from_raw_parts_mut(out_ptr, budget);
    match compression::lz4_compress_block_into(input, out) {
        Some(n) => n as i64,
        None => -2,
    }
}

/// Wire-compatible fast 64-bit chunk checksum (matches Dart `ChunkDiskIO.fastChunkHash`
/// bit-for-bit) so sender/receiver can compute hash + LZ4 in one FFI crossing.
#[inline]
pub fn fast_chunk_hash_64(data: &[u8]) -> u64 {
    let mut h1: u32 = 0x811c9dc5;
    let mut h2: u32 = 0xcbf29ce4;
    let mut chunks = data.chunks_exact(4);
    let mut i: usize = 0;
    for chunk in &mut chunks {
        let w = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        h1 = (h1 ^ w).wrapping_mul(0x01000193);
        h2 = (h2 ^ (w >> 16) ^ ((i & 0xFFFF) as u32)).wrapping_mul(0x27d4eb2d);
        i += 4;
    }
    for &byte in chunks.remainder() {
        let b = byte as u32;
        h1 = (h1 ^ b).wrapping_mul(0x01000193);
        h2 = (h2 ^ b).wrapping_mul(0x27d4eb2d);
    }
    ((h1 as u64) << 32) | (h2 as u64)
}

/// C-FFI: single-crossing hash + entropy probe + zero-alloc in-place LZ4 compress.
/// Always writes the wire-compatible fast 64-bit hash to `*out_hash`.
/// Returns compressed byte count (`> 0`) if LZ4 beat input by >= 6%, or `0` if caller
/// should send raw uncompressed bytes, or `< 0` on invalid pointers.
#[no_mangle]
pub unsafe extern "C" fn ds_hash_and_lz4_compress(
    in_ptr: *const u8,
    in_len: usize,
    try_compress: i32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_hash: *mut u64,
) -> i64 {
    if out_hash.is_null() || (in_ptr.is_null() && in_len > 0) {
        return -1;
    }
    if in_len == 0 {
        *out_hash = 0x811c_9dc5_cbf2_9ce4;
        return 0;
    }
    let input = std::slice::from_raw_parts(in_ptr, in_len);
    *out_hash = fast_chunk_hash_64(input);
    if try_compress == 0 || out_ptr.is_null() || !compression::is_likely_compressible(input) {
        return 0;
    }
    let budget = out_cap.min(in_len.saturating_mul(94) / 100);
    if budget == 0 {
        return 0;
    }
    let out = std::slice::from_raw_parts_mut(out_ptr, budget);
    match compression::lz4_compress_block_into(input, out) {
        Some(n) => n as i64,
        None => 0,
    }
}

/// C-FFI: single-crossing zero-alloc LZ4 decompress + wire-compatible fast 64-bit hash.
/// Returns decompressed byte count (`== expected_len`), or negative error code.
#[no_mangle]
pub unsafe extern "C" fn ds_lz4_decompress_and_hash(
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut u8,
    expected_len: usize,
    out_hash: *mut u64,
) -> i64 {
    if in_ptr.is_null() || out_ptr.is_null() || out_hash.is_null() || expected_len == 0 {
        return -1;
    }
    let input = std::slice::from_raw_parts(in_ptr, in_len);
    let out = std::slice::from_raw_parts_mut(out_ptr, expected_len);
    match compression::lz4_decompress_block_into(input, out, expected_len) {
        Ok(n) => {
            *out_hash = fast_chunk_hash_64(&out[..n]);
            n as i64
        }
        Err(_) => -2,
    }
}

/// C-FFI: decompresses LZ4 block `in_ptr[..in_len]` directly into `out_ptr[..expected_len]`.
/// Returns decompressed byte count (`== expected_len`), or negative error code.
#[no_mangle]
pub unsafe extern "C" fn ds_lz4_decompress(
    in_ptr: *const u8,
    in_len: usize,
    out_ptr: *mut u8,
    expected_len: usize,
) -> i64 {
    if in_ptr.is_null() || out_ptr.is_null() || expected_len == 0 {
        return -1;
    }
    let input = std::slice::from_raw_parts(in_ptr, in_len);
    let out = std::slice::from_raw_parts_mut(out_ptr, expected_len);
    match compression::lz4_decompress_block_into(input, out, expected_len) {
        Ok(n) => n as i64,
        Err(_) => -2,
    }
}

/// C-FFI: returns the DS1 protocol version implemented by this core library.
#[no_mangle]
pub extern "C" fn ds_protocol_version() -> u8 {
    PROTOCOL_VERSION
}

/// C-FFI: computes FNV-1a 64-bit checksum for a raw chunk buffer.
#[no_mangle]
pub unsafe extern "C" fn ds_chunk_fnv64(ptr: *const u8, len: usize) -> u64 {
    if ptr.is_null() || len == 0 {
        return crypto::FNV_OFFSET_BASIS;
    }
    let slice = std::slice::from_raw_parts(ptr, len);
    crypto::fnv1a_64(slice)
}

/// C-FFI: computes recommended adaptive chunk size in bytes.
#[no_mangle]
pub extern "C" fn ds_adaptive_chunk_size(
    file_bytes: u64,
    available_ram_mb: u64,
    est_throughput_mbps: f64,
    active_transports: u32,
) -> usize {
    chunking::recommended_chunk_size(
        file_bytes,
        available_ram_mb,
        est_throughput_mbps,
        active_transports as usize,
    )
}
