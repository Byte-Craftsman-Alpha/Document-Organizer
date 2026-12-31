//! Optional native Rust accelerator for Vaulty Direct Share.
//!
//! Provides C-FFI entry points for memory-bounded, streaming:
//! - FNV-1a 64-bit chunk hashing (`vaulty_fnv64`)
//! - File chunk inspection/splitting (`vaulty_chunk_file`)
//! - Offset-accurate file reconstruction from chunks (`vaulty_reconstruct_chunk`)
//!
//! Safe against null pointers, integer overflow, and oversized allocations.
//! Uses a fixed 256 KiB stack/heap streaming buffer so RAM stays tiny even on
//! 2-3 GB RAM Android devices.

use std::ffi::CStr;
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::raw::c_char;
use std::slice;

const FNV_OFFSET_BASIS: u64 = 0xcbf29ce484222325;
const FNV_PRIME: u64 = 0x100000001b3;
const IO_BUF_BYTES: usize = 256 * 1024;

#[inline]
fn fnv1a_64_update(mut hash: u64, data: &[u8]) -> u64 {
    for &b in data {
        hash ^= b as u64;
        hash = hash.wrapping_mul(FNV_PRIME);
    }
    hash
}

/// Computes Vaulty's exact wire-compatible fast 64-bit chunk checksum (matches
/// Dart `ChunkDiskIO.fastChunkHash` bit-for-bit) in native Rust speed.
/// Returns the high 32 bits (`h1`) in bits 63..32 and low 32 bits (`h2`) in bits 31..0.
#[no_mangle]
pub unsafe extern "C" fn vaulty_fast_chunk_hash(ptr: *const u8, len: usize) -> u64 {
    let mut h1: u32 = 0x811c9dc5;
    let mut h2: u32 = 0xcbf29ce4;
    if ptr.is_null() || len == 0 {
        return ((h1 as u64) << 32) | (h2 as u64);
    }
    let data = slice::from_raw_parts(ptr, len);
    let mut i: usize = 0;
    while i + 4 <= len {
        let w = u32::from_le_bytes([data[i], data[i + 1], data[i + 2], data[i + 3]]);
        h1 = (h1 ^ w).wrapping_mul(0x01000193);
        h2 = (h2 ^ (w >> 16) ^ ((i & 0xFFFF) as u32)).wrapping_mul(0x27d4eb2d);
        i += 4;
    }
    while i < len {
        let b = data[i] as u32;
        h1 = (h1 ^ b).wrapping_mul(0x01000193);
        h2 = (h2 ^ b).wrapping_mul(0x27d4eb2d);
        i += 1;
    }
    ((h1 as u64) << 32) | (h2 as u64)
}

/// Computes the FNV-1a 64-bit hash for a raw byte buffer.
#[no_mangle]
pub unsafe extern "C" fn vaulty_fnv64(ptr: *const u8, len: usize) -> u64 {
    if ptr.is_null() || len == 0 {
        return FNV_OFFSET_BASIS;
    }
    let data = slice::from_raw_parts(ptr, len);
    fnv1a_64_update(FNV_OFFSET_BASIS, data)
}

/// Verifies that a raw byte buffer matches `expected_hash` (FNV-1a 64-bit).
/// Returns `1` on match, `0` on mismatch.
#[no_mangle]
pub unsafe extern "C" fn vaulty_verify_chunk_fnv64(
    ptr: *const u8,
    len: usize,
    expected_hash: u64,
) -> i32 {
    if vaulty_fnv64(ptr, len) == expected_hash {
        1
    } else {
        0
    }
}

/// Streams a file from disk into fixed-size chunks and writes each chunk's
/// FNV-1a 64-bit hash into `out_hashes` (capacity: `max_chunks`).
///
/// Returns the number of chunks processed, or a negative error code:
/// - `-1`: invalid pointer or chunk_size == 0
/// - `-2`: failed to open source file
/// - `-3`: I/O error while reading
/// - `-4`: `out_hashes` capacity too small
#[no_mangle]
pub unsafe extern "C" fn vaulty_hash_file_chunks(
    path_ptr: *const c_char,
    chunk_size: usize,
    out_hashes: *mut u64,
    max_chunks: usize,
) -> i64 {
    if path_ptr.is_null() || out_hashes.is_null() || chunk_size == 0 {
        return -1;
    }
    let c_path = match CStr::from_ptr(path_ptr).to_str() {
        Ok(s) => s,
        Err(_) => return -1,
    };
    let mut file = match File::open(c_path) {
        Ok(f) => f,
        Err(_) => return -2,
    };
    let hashes = slice::from_raw_parts_mut(out_hashes, max_chunks);
    let mut buf = vec![0u8; IO_BUF_BYTES.min(chunk_size)];
    let mut chunk_idx: usize = 0;
    let mut remaining_in_chunk = chunk_size;
    let mut current_hash = FNV_OFFSET_BASIS;
    let mut any_in_chunk = false;

    loop {
        let to_read = buf.len().min(remaining_in_chunk);
        let n = match file.read(&mut buf[..to_read]) {
            Ok(n) => n,
            Err(_) => return -3,
        };
        if n == 0 {
            if any_in_chunk {
                if chunk_idx >= max_chunks {
                    return -4;
                }
                hashes[chunk_idx] = current_hash;
                chunk_idx += 1;
            }
            break;
        }
        current_hash = fnv1a_64_update(current_hash, &buf[..n]);
        remaining_in_chunk -= n;
        any_in_chunk = true;

        if remaining_in_chunk == 0 {
            if chunk_idx >= max_chunks {
                return -4;
            }
            hashes[chunk_idx] = current_hash;
            chunk_idx += 1;
            remaining_in_chunk = chunk_size;
            current_hash = FNV_OFFSET_BASIS;
            any_in_chunk = false;
        }
    }
    chunk_idx as i64
}

/// Writes a received chunk directly at `offset` in the destination file
/// (random-access reconstruction with zero extra full-file copy).
///
/// Returns `0` on success, negative on error.
#[no_mangle]
pub unsafe extern "C" fn vaulty_reconstruct_chunk(
    dest_path_ptr: *const c_char,
    offset: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    if dest_path_ptr.is_null() || (data_ptr.is_null() && data_len > 0) {
        return -1;
    }
    let c_path = match CStr::from_ptr(dest_path_ptr).to_str() {
        Ok(s) => s,
        Err(_) => return -1,
    };
    let mut file = match OpenOptions::new().create(true).write(true).open(c_path) {
        Ok(f) => f,
        Err(_) => return -2,
    };
    if file.seek(SeekFrom::Start(offset)).is_err() {
        return -3;
    }
    if data_len > 0 {
        let data = slice::from_raw_parts(data_ptr, data_len);
        if file.write_all(data).is_err() {
            return -4;
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_chunk_hash_matches_known_empty() {
        let h = unsafe { vaulty_fast_chunk_hash(std::ptr::null(), 0) };
        assert_eq!(h, 0x811c_9dc5_cbf2_9ce4);
    }

    #[test]
    fn fnv64_deterministic() {
        let bytes = b"vaulty-direct-share";
        let h1 = unsafe { vaulty_fnv64(bytes.as_ptr(), bytes.len()) };
        let h2 = unsafe { vaulty_fnv64(bytes.as_ptr(), bytes.len()) };
        assert_eq!(h1, h2);
        assert_eq!(
            unsafe { vaulty_verify_chunk_fnv64(bytes.as_ptr(), bytes.len(), h1) },
            1
        );
        assert_eq!(
            unsafe { vaulty_verify_chunk_fnv64(bytes.as_ptr(), bytes.len(), h1 ^ 1) },
            0
        );
    }
}
