//! Optional native Rust accelerator for Vaulty Direct Share.
//!
//! Provides C-FFI entry points for memory-bounded, hardware-accelerated:
//! - Hardware AES-256-GCM authenticated encryption/decryption (AES-NI / PCLMULQDQ on x86_64)
//! - Hardware SHA-256 hashing (`sha2` with runtime CPU feature dispatch)
//! - Wire-compatible fast 64-bit chunk checksum (`vaulty_fast_chunk_hash`)
//! - FNV-1a 64-bit chunk hashing (`vaulty_fnv64`)
//! - File chunk inspection/splitting (`vaulty_hash_file_chunks`)
//! - Offset-accurate file reconstruction from chunks (`vaulty_reconstruct_chunk`)
//!
//! Safe against null pointers, integer overflow, and oversized allocations.

use aes_gcm::aead::{AeadInPlace, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce, Tag};
use sha2::{Digest, Sha256};
use std::ffi::CStr;
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::raw::c_char;
use std::slice;

pub mod dataplane;
pub mod delta;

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

/// Computes SHA-256 over `data_ptr[..data_len]` and writes the 32-byte digest into `out_digest_ptr`.
/// Returns `0` on success, `-1` on invalid arguments.
#[no_mangle]
pub unsafe extern "C" fn vaulty_sha256(
    data_ptr: *const u8,
    data_len: usize,
    out_digest_ptr: *mut u8,
) -> i32 {
    if out_digest_ptr.is_null() || (data_ptr.is_null() && data_len > 0) {
        return -1;
    }
    let data = if data_len == 0 {
        &[]
    } else {
        slice::from_raw_parts(data_ptr, data_len)
    };
    let digest = Sha256::digest(data);
    std::ptr::copy_nonoverlapping(digest.as_ptr(), out_digest_ptr, 32);
    0
}

/// Encrypts `pt_ptr[..pt_len]` with AES-256-GCM directly into `out_ptr[..pt_len + 16]`
/// (ciphertext followed immediately by the 16-byte authentication tag).
/// Returns total written bytes (`pt_len + 16`), or negative error code.
#[no_mangle]
pub unsafe extern "C" fn vaulty_aes256_gcm_seal(
    key_ptr: *const u8,
    nonce_ptr: *const u8,
    aad_ptr: *const u8,
    aad_len: usize,
    pt_ptr: *const u8,
    pt_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
) -> i64 {
    vaulty_aes256_gcm_seal_parts(
        key_ptr,
        nonce_ptr,
        aad_ptr,
        aad_len,
        std::ptr::null(),
        0,
        pt_ptr,
        pt_len,
        out_ptr,
        out_cap,
    )
}

/// Zero-copy scatter AES-256-GCM seal: encrypts `prefix || body` directly into
/// `out_ptr[..prefix_len + body_len + 16]` without an intermediate concatenation buffer.
/// Returns total written bytes (`prefix_len + body_len + 16`), or negative error code.
#[no_mangle]
pub unsafe extern "C" fn vaulty_aes256_gcm_seal_parts(
    key_ptr: *const u8,
    nonce_ptr: *const u8,
    aad_ptr: *const u8,
    aad_len: usize,
    prefix_ptr: *const u8,
    prefix_len: usize,
    body_ptr: *const u8,
    body_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
) -> i64 {
    if key_ptr.is_null()
        || nonce_ptr.is_null()
        || out_ptr.is_null()
        || (aad_ptr.is_null() && aad_len > 0)
        || (prefix_ptr.is_null() && prefix_len > 0)
        || (body_ptr.is_null() && body_len > 0)
    {
        return -1;
    }
    let Some(pt_len) = prefix_len.checked_add(body_len) else {
        return -1;
    };
    let Some(total_len) = pt_len.checked_add(16) else {
        return -1;
    };
    if out_cap < total_len {
        return -1;
    }

    let key = slice::from_raw_parts(key_ptr, 32);
    let nonce_bytes = slice::from_raw_parts(nonce_ptr, 12);
    let aad = if aad_len == 0 {
        &[]
    } else {
        slice::from_raw_parts(aad_ptr, aad_len)
    };
    let cipher = match Aes256Gcm::new_from_slice(key) {
        Ok(c) => c,
        Err(_) => return -1,
    };

    let out = slice::from_raw_parts_mut(out_ptr, total_len);
    if prefix_len > 0 {
        std::ptr::copy_nonoverlapping(prefix_ptr, out.as_mut_ptr(), prefix_len);
    }
    if body_len > 0 {
        std::ptr::copy_nonoverlapping(body_ptr, out.as_mut_ptr().add(prefix_len), body_len);
    }
    let tag = match cipher.encrypt_in_place_detached(
        Nonce::from_slice(nonce_bytes),
        aad,
        &mut out[..pt_len],
    ) {
        Ok(t) => t,
        Err(_) => return -2,
    };
    out[pt_len..total_len].copy_from_slice(tag.as_slice());
    total_len as i64
}

/// Decrypts `ct_tag_ptr[..ct_tag_len]` (ciphertext followed by 16-byte tag) with AES-256-GCM
/// directly into `out_ptr[..ct_tag_len - 16]`.
/// Returns plaintext length, `-1` on invalid args, or `-2` on authentication tag failure.
#[no_mangle]
pub unsafe extern "C" fn vaulty_aes256_gcm_open(
    key_ptr: *const u8,
    nonce_ptr: *const u8,
    aad_ptr: *const u8,
    aad_len: usize,
    ct_tag_ptr: *const u8,
    ct_tag_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
) -> i64 {
    if key_ptr.is_null()
        || nonce_ptr.is_null()
        || ct_tag_ptr.is_null()
        || ct_tag_len < 16
        || (aad_ptr.is_null() && aad_len > 0)
    {
        return -1;
    }
    let pt_len = ct_tag_len - 16;
    if (out_ptr.is_null() && pt_len > 0) || out_cap < pt_len {
        return -1;
    }

    let key = slice::from_raw_parts(key_ptr, 32);
    let nonce_bytes = slice::from_raw_parts(nonce_ptr, 12);
    let aad = if aad_len == 0 {
        &[]
    } else {
        slice::from_raw_parts(aad_ptr, aad_len)
    };
    let ct_tag = slice::from_raw_parts(ct_tag_ptr, ct_tag_len);
    let cipher = match Aes256Gcm::new_from_slice(key) {
        Ok(c) => c,
        Err(_) => return -1,
    };

    let mut dummy = [0u8; 0];
    let out = if pt_len == 0 {
        &mut dummy[..]
    } else {
        let s = slice::from_raw_parts_mut(out_ptr, pt_len);
        std::ptr::copy_nonoverlapping(ct_tag.as_ptr(), s.as_mut_ptr(), pt_len);
        s
    };
    let tag = Tag::from_slice(&ct_tag[pt_len..]);
    match cipher.decrypt_in_place_detached(Nonce::from_slice(nonce_bytes), aad, out, tag) {
        Ok(()) => pt_len as i64,
        Err(_) => {
            // Wipe unauthenticated output bytes before returning failure.
            out.fill(0);
            -2
        }
    }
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

    #[test]
    fn aes256_gcm_round_trip_parts_and_tamper_reject() {
        let key = [0x42u8; 32];
        let nonce = [0x07u8; 12];
        let aad = [0x11u8];
        let prefix = b"HDR-28-BYTES-PREFIX-12345678";
        let body = b"Vaulty hardware-accelerated AES-256-GCM payload!";
        let mut combined = Vec::with_capacity(prefix.len() + body.len());
        combined.extend_from_slice(prefix);
        combined.extend_from_slice(body);

        let mut ct1 = vec![0u8; combined.len() + 16];
        let mut ct2 = vec![0u8; combined.len() + 16];
        let n1 = unsafe {
            vaulty_aes256_gcm_seal(
                key.as_ptr(),
                nonce.as_ptr(),
                aad.as_ptr(),
                aad.len(),
                combined.as_ptr(),
                combined.len(),
                ct1.as_mut_ptr(),
                ct1.len(),
            )
        };
        let n2 = unsafe {
            vaulty_aes256_gcm_seal_parts(
                key.as_ptr(),
                nonce.as_ptr(),
                aad.as_ptr(),
                aad.len(),
                prefix.as_ptr(),
                prefix.len(),
                body.as_ptr(),
                body.len(),
                ct2.as_mut_ptr(),
                ct2.len(),
            )
        };
        assert_eq!(n1, (combined.len() + 16) as i64);
        assert_eq!(n2, n1);
        assert_eq!(ct1, ct2);

        let mut pt = vec![0u8; combined.len()];
        let dec = unsafe {
            vaulty_aes256_gcm_open(
                key.as_ptr(),
                nonce.as_ptr(),
                aad.as_ptr(),
                aad.len(),
                ct1.as_ptr(),
                ct1.len(),
                pt.as_mut_ptr(),
                pt.len(),
            )
        };
        assert_eq!(dec, combined.len() as i64);
        assert_eq!(pt, combined);

        // Tamper 1 byte -> must fail with -2 and wipe output
        ct1[0] ^= 0xFF;
        let bad = unsafe {
            vaulty_aes256_gcm_open(
                key.as_ptr(),
                nonce.as_ptr(),
                aad.as_ptr(),
                aad.len(),
                ct1.as_ptr(),
                ct1.len(),
                pt.as_mut_ptr(),
                pt.len(),
            )
        };
        assert_eq!(bad, -2);
        assert!(pt.iter().all(|&b| b == 0));
    }

    #[test]
    fn sha256_matches_empty_vector() {
        let mut digest = [0u8; 32];
        assert_eq!(unsafe { vaulty_sha256(std::ptr::null(), 0, digest.as_mut_ptr()) }, 0);
        assert_eq!(
            digest[..4],
            [0xe3, 0xb0, 0xc4, 0x42],
        );
    }
}
