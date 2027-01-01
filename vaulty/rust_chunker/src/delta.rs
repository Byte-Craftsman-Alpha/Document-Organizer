//! Pure-Rust high-speed hashing (`BLAKE3` + `XXH3-64`) and `FastCDC`
//! Content-Defined Chunking delta sync for Vaulty Direct Share.
//!
//! When updating an existing file (APK, backup archive, DB, document), FastCDC
//! detects shifted unchanged byte ranges and transfers ONLY changed blocks
//! (often shrinking a 500 MB update down to a few MB — 20x–100x faster!).

use direct_share_core::compression::{is_likely_compressible, lz4_compress_block_into, lz4_decompress_block_into};
use fastcdc::v2020::FastCDC;
use std::collections::HashMap;
use std::ffi::CStr;
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::os::raw::c_char;
use std::slice;
use xxhash_rust::xxh3::xxh3_64;

const SIG_MAGIC: &[u8; 4] = b"VCD1";
const DELTA_MAGIC: &[u8; 4] = b"VDPD";
const OP_COPY_BASE: u8 = 0;
const OP_LIT_RAW: u8 = 1;
const OP_LIT_LZ4: u8 = 2;

#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct DeltaStats {
    pub total_chunks: u64,
    pub reused_chunks: u64,
    pub literal_chunks: u64,
    pub src_bytes: u64,
    pub reused_bytes: u64,
    pub patch_bytes: u64,
}

/// Computes `XXH3-64` checksum (pure Rust, ~10–30 GB/s).
#[no_mangle]
pub unsafe extern "C" fn vaulty_xxh3_64(ptr: *const u8, len: usize) -> u64 {
    if ptr.is_null() || len == 0 {
        return xxh3_64(&[]);
    }
    xxh3_64(slice::from_raw_parts(ptr, len))
}

/// Computes 32-byte cryptographic `BLAKE3` digest over a raw buffer.
#[no_mangle]
pub unsafe extern "C" fn vaulty_blake3_buf(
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
    let hash = blake3::hash(data);
    std::ptr::copy_nonoverlapping(hash.as_bytes().as_ptr(), out_digest_ptr, 32);
    0
}

/// Computes 32-byte cryptographic `BLAKE3` digest by streaming a file from disk.
#[no_mangle]
pub unsafe extern "C" fn vaulty_blake3_file(
    path_ptr: *const c_char,
    out_digest_ptr: *mut u8,
) -> i32 {
    if path_ptr.is_null() || out_digest_ptr.is_null() {
        return -1;
    }
    let Ok(path) = CStr::from_ptr(path_ptr).to_str() else {
        return -1;
    };
    let Ok(file) = File::open(path) else {
        return -2;
    };
    let mut reader = BufReader::with_capacity(1024 * 1024, file);
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; 1024 * 1024];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                hasher.update(&buf[..n]);
            }
            Err(_) => return -3,
        }
    }
    let hash = hasher.finalize();
    std::ptr::copy_nonoverlapping(hash.as_bytes().as_ptr(), out_digest_ptr, 32);
    0
}

fn chunk_params(avg_size: u32) -> (usize, usize, usize) {
    let avg = avg_size.clamp(16 * 1024, 1024 * 1024) as usize;
    let min = (avg / 4).max(4 * 1024);
    let max = avg.saturating_mul(2).min(4 * 1024 * 1024);
    (min, avg, max)
}

/// Builds a compact FastCDC + BLAKE3-128 signature file for `base_path`.
/// Returns chunk count (`>= 0`), or negative error code.
#[no_mangle]
pub unsafe extern "C" fn vaulty_fastcdc_signature(
    path_ptr: *const c_char,
    avg_size: u32,
    out_sig_path_ptr: *const c_char,
) -> i64 {
    if path_ptr.is_null() || out_sig_path_ptr.is_null() {
        return -1;
    }
    let (Ok(src_path), Ok(sig_path)) = (
        CStr::from_ptr(path_ptr).to_str(),
        CStr::from_ptr(out_sig_path_ptr).to_str(),
    ) else {
        return -1;
    };
    let Ok(data) = std::fs::read(src_path) else {
        return -2;
    };
    let (min_sz, avg_sz, max_sz) = chunk_params(avg_size);
    let chunker = FastCDC::new(&data, min_sz, avg_sz, max_sz);
    let mut entries: Vec<(u64, u32, [u8; 16])> = Vec::new();
    for ch in chunker {
        let slice = &data[ch.offset..ch.offset + ch.length];
        let h = blake3::hash(slice);
        let mut h16 = [0u8; 16];
        h16.copy_from_slice(&h.as_bytes()[..16]);
        entries.push((ch.offset as u64, ch.length as u32, h16));
    }

    let Ok(out_file) = File::create(sig_path) else {
        return -3;
    };
    let mut w = BufWriter::with_capacity(256 * 1024, out_file);
    let header_ok = w.write_all(SIG_MAGIC).is_ok()
        && w.write_all(&(data.len() as u64).to_be_bytes()).is_ok()
        && w.write_all(&(avg_sz as u32).to_be_bytes()).is_ok()
        && w.write_all(&(entries.len() as u32).to_be_bytes()).is_ok();
    if !header_ok {
        return -4;
    }
    for (off, len, h16) in &entries {
        if w.write_all(&off.to_be_bytes()).is_err()
            || w.write_all(&len.to_be_bytes()).is_err()
            || w.write_all(h16).is_err()
        {
            return -4;
        }
    }
    if w.flush().is_err() {
        return -4;
    }
    entries.len() as i64
}

/// Plans and writes a self-contained delta patch from `src_path` against `base_sig_path`.
/// Uses LZ4 compression on literal (changed) blocks whenever compressible.
#[no_mangle]
pub unsafe extern "C" fn vaulty_fastcdc_plan_delta(
    src_path_ptr: *const c_char,
    base_sig_path_ptr: *const c_char,
    out_delta_path_ptr: *const c_char,
    out_stats_ptr: *mut DeltaStats,
) -> i32 {
    if src_path_ptr.is_null()
        || base_sig_path_ptr.is_null()
        || out_delta_path_ptr.is_null()
        || out_stats_ptr.is_null()
    {
        return -1;
    }
    let (Ok(src_path), Ok(sig_path), Ok(delta_path)) = (
        CStr::from_ptr(src_path_ptr).to_str(),
        CStr::from_ptr(base_sig_path_ptr).to_str(),
        CStr::from_ptr(out_delta_path_ptr).to_str(),
    ) else {
        return -1;
    };

    let Ok(sig_bytes) = std::fs::read(sig_path) else {
        return -2;
    };
    if sig_bytes.len() < 20 || &sig_bytes[0..4] != SIG_MAGIC {
        return -3;
    }
    let avg_sz = u32::from_be_bytes([sig_bytes[12], sig_bytes[13], sig_bytes[14], sig_bytes[15]]);
    let count = u32::from_be_bytes([sig_bytes[16], sig_bytes[17], sig_bytes[18], sig_bytes[19]]) as usize;
    if sig_bytes.len() < 20 + count * 28 {
        return -3;
    }
    let mut base_map: HashMap<[u8; 16], (u64, u32)> = HashMap::with_capacity(count);
    let mut pos = 20usize;
    for _ in 0..count {
        let off = u64::from_be_bytes(sig_bytes[pos..pos + 8].try_into().unwrap());
        let len = u32::from_be_bytes(sig_bytes[pos + 8..pos + 12].try_into().unwrap());
        let mut h16 = [0u8; 16];
        h16.copy_from_slice(&sig_bytes[pos + 12..pos + 28]);
        base_map.entry(h16).or_insert((off, len));
        pos += 28;
    }

    let Ok(data) = std::fs::read(src_path) else {
        return -4;
    };
    let (min_sz, avg_clamped, max_sz) = chunk_params(avg_sz);
    let chunker = FastCDC::new(&data, min_sz, avg_clamped, max_sz);

    let Ok(out_file) = File::create(delta_path) else {
        return -5;
    };
    let mut w = BufWriter::with_capacity(512 * 1024, out_file);
    let mut ops_count = 0u32;
    let mut stats = DeltaStats {
        src_bytes: data.len() as u64,
        ..Default::default()
    };

    // Reserve 16-byte header; back-fill `ops_count` at end.
    if w.write_all(DELTA_MAGIC).is_err()
        || w.write_all(&(data.len() as u64).to_be_bytes()).is_err()
        || w.write_all(&0u32.to_be_bytes()).is_err()
    {
        return -6;
    }
    let mut patch_bytes = 16u64;
    let mut lz4_buf = Vec::new();

    for ch in chunker {
        let slice = &data[ch.offset..ch.offset + ch.length];
        let h = blake3::hash(slice);
        let mut h16 = [0u8; 16];
        h16.copy_from_slice(&h.as_bytes()[..16]);
        stats.total_chunks += 1;
        ops_count += 1;

        if let Some(&(base_off, base_len)) = base_map.get(&h16) {
            if base_len as usize == slice.len() {
                if w.write_all(&[OP_COPY_BASE]).is_err()
                    || w.write_all(&base_off.to_be_bytes()).is_err()
                    || w.write_all(&base_len.to_be_bytes()).is_err()
                {
                    return -6;
                }
                patch_bytes += 13;
                stats.reused_chunks += 1;
                stats.reused_bytes += slice.len() as u64;
                continue;
            }
        }

        stats.literal_chunks += 1;
        let wrote_lz4 = if slice.len() >= 4096 && is_likely_compressible(slice) {
            let budget = slice.len().saturating_mul(94) / 100;
            if lz4_buf.len() < budget {
                lz4_buf.resize(budget, 0);
            }
            if let Some(n) = lz4_compress_block_into(slice, &mut lz4_buf[..budget]) {
                let ok = w.write_all(&[OP_LIT_LZ4]).is_ok()
                    && w.write_all(&(slice.len() as u32).to_be_bytes()).is_ok()
                    && w.write_all(&(n as u32).to_be_bytes()).is_ok()
                    && w.write_all(&lz4_buf[..n]).is_ok();
                if !ok {
                    return -6;
                }
                patch_bytes += 9 + n as u64;
                true
            } else {
                false
            }
        } else {
            false
        };
        if !wrote_lz4 {
            if w.write_all(&[OP_LIT_RAW]).is_err()
                || w.write_all(&(slice.len() as u32).to_be_bytes()).is_err()
                || w.write_all(slice).is_err()
            {
                return -6;
            }
            patch_bytes += 5 + slice.len() as u64;
        }
    }

    if w.flush().is_err() {
        return -6;
    }
    let mut inner = match w.into_inner() {
        Ok(f) => f,
        Err(_) => return -6,
    };
    if inner.seek(SeekFrom::Start(12)).is_err()
        || inner.write_all(&ops_count.to_be_bytes()).is_err()
    {
        return -6;
    }
    stats.patch_bytes = patch_bytes;
    *out_stats_ptr = stats;
    0
}

/// Reconstructs `out_dest_path` from `base_path` + `delta_path` losslessly.
#[no_mangle]
pub unsafe extern "C" fn vaulty_fastcdc_apply_delta(
    base_path_ptr: *const c_char,
    delta_path_ptr: *const c_char,
    out_dest_ptr: *const c_char,
) -> i32 {
    if base_path_ptr.is_null() || delta_path_ptr.is_null() || out_dest_ptr.is_null() {
        return -1;
    }
    let (Ok(base_path), Ok(delta_path), Ok(dest_path)) = (
        CStr::from_ptr(base_path_ptr).to_str(),
        CStr::from_ptr(delta_path_ptr).to_str(),
        CStr::from_ptr(out_dest_ptr).to_str(),
    ) else {
        return -1;
    };

    let Ok(mut base_file) = File::open(base_path) else {
        return -2;
    };
    let Ok(delta_file) = File::open(delta_path) else {
        return -3;
    };
    let Ok(out_file) = File::create(dest_path) else {
        return -4;
    };
    let mut r = BufReader::with_capacity(512 * 1024, delta_file);
    let mut w = BufWriter::with_capacity(1024 * 1024, out_file);

    let mut hdr = [0u8; 16];
    if r.read_exact(&mut hdr).is_err() || &hdr[0..4] != DELTA_MAGIC {
        return -5;
    }
    let expected_size = u64::from_be_bytes(hdr[4..12].try_into().unwrap());
    let ops_count = u32::from_be_bytes(hdr[12..16].try_into().unwrap()) as usize;

    let mut buf = Vec::new();
    let mut plain = Vec::new();
    let mut written = 0u64;

    for _ in 0..ops_count {
        let mut tag = [0u8; 1];
        if r.read_exact(&mut tag).is_err() {
            return -6;
        }
        match tag[0] {
            OP_COPY_BASE => {
                let mut entry = [0u8; 12];
                if r.read_exact(&mut entry).is_err() {
                    return -6;
                }
                let off = u64::from_be_bytes(entry[0..8].try_into().unwrap());
                let len = u32::from_be_bytes(entry[8..12].try_into().unwrap()) as usize;
                if buf.len() < len {
                    buf.resize(len, 0);
                }
                if base_file.seek(SeekFrom::Start(off)).is_err()
                    || base_file.read_exact(&mut buf[..len]).is_err()
                    || w.write_all(&buf[..len]).is_err()
                {
                    return -7;
                }
                written += len as u64;
            }
            OP_LIT_RAW => {
                let mut len_b = [0u8; 4];
                if r.read_exact(&mut len_b).is_err() {
                    return -6;
                }
                let len = u32::from_be_bytes(len_b) as usize;
                if buf.len() < len {
                    buf.resize(len, 0);
                }
                if r.read_exact(&mut buf[..len]).is_err() || w.write_all(&buf[..len]).is_err() {
                    return -7;
                }
                written += len as u64;
            }
            OP_LIT_LZ4 => {
                let mut lens = [0u8; 8];
                if r.read_exact(&mut lens).is_err() {
                    return -6;
                }
                let orig_len = u32::from_be_bytes(lens[0..4].try_into().unwrap()) as usize;
                let comp_len = u32::from_be_bytes(lens[4..8].try_into().unwrap()) as usize;
                if buf.len() < comp_len {
                    buf.resize(comp_len, 0);
                }
                if plain.len() < orig_len {
                    plain.resize(orig_len, 0);
                }
                if r.read_exact(&mut buf[..comp_len]).is_err()
                    || lz4_decompress_block_into(&buf[..comp_len], &mut plain[..orig_len], orig_len)
                        .is_err()
                    || w.write_all(&plain[..orig_len]).is_err()
                {
                    return -8;
                }
                written += orig_len as u64;
            }
            _ => return -5,
        }
    }
    if w.flush().is_err() || written != expected_size {
        return -9;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::time::Instant;

    #[test]
    fn fastcdc_delta_sync_handles_shifted_insert_and_matches_blake3() {
        let tmp = std::env::temp_dir().join(format!("vaulty_fastcdc_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let base = tmp.join("base64m.bin");
        let updated = tmp.join("updated64m.bin");
        let sig = tmp.join("base.sig");
        let delta = tmp.join("update.delta");
        let rebuilt = tmp.join("rebuilt.bin");

        let mut data = vec![0u8; 64 * 1024 * 1024];
        let mut x = 0xCAFE_BABEu32;
        for b in &mut data {
            x = x.wrapping_mul(1664525).wrapping_add(1013904223);
            *b = (x >> 24) as u8;
        }
        std::fs::write(&base, &data).unwrap();

        // Insert 1 MB in the middle (shifts every subsequent byte offset — fixed chunking fails!).
        let mut inserted = vec![0x77u8; 1024 * 1024];
        for (i, b) in inserted.iter_mut().enumerate() {
            *b = ((i * 31) & 0xFF) as u8;
        }
        let mut new_data = Vec::with_capacity(data.len() + inserted.len());
        new_data.extend_from_slice(&data[..20 * 1024 * 1024]);
        new_data.extend_from_slice(&inserted);
        new_data.extend_from_slice(&data[20 * 1024 * 1024..]);
        std::fs::write(&updated, &new_data).unwrap();

        let c_base = CString::new(base.to_str().unwrap()).unwrap();
        let c_upd = CString::new(updated.to_str().unwrap()).unwrap();
        let c_sig = CString::new(sig.to_str().unwrap()).unwrap();
        let c_delta = CString::new(delta.to_str().unwrap()).unwrap();
        let c_rebuilt = CString::new(rebuilt.to_str().unwrap()).unwrap();

        let t0 = Instant::now();
        let chunks = unsafe { vaulty_fastcdc_signature(c_base.as_ptr(), 256 * 1024, c_sig.as_ptr()) };
        let sig_ms = t0.elapsed().as_secs_f64() * 1000.0;
        assert!(chunks > 50);

        let t1 = Instant::now();
        let mut stats = DeltaStats::default();
        let rc = unsafe {
            vaulty_fastcdc_plan_delta(
                c_upd.as_ptr(),
                c_sig.as_ptr(),
                c_delta.as_ptr(),
                &mut stats,
            )
        };
        let plan_ms = t1.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(rc, 0);

        let t2 = Instant::now();
        let rc2 = unsafe {
            vaulty_fastcdc_apply_delta(c_base.as_ptr(), c_delta.as_ptr(), c_rebuilt.as_ptr())
        };
        let apply_ms = t2.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(rc2, 0);

        let mut d1 = [0u8; 32];
        let mut d2 = [0u8; 32];
        assert_eq!(unsafe { vaulty_blake3_file(c_upd.as_ptr(), d1.as_mut_ptr()) }, 0);
        assert_eq!(unsafe { vaulty_blake3_file(c_rebuilt.as_ptr(), d2.as_mut_ptr()) }, 0);
        assert_eq!(d1, d2);

        let ratio = (stats.src_bytes as f64) / (stats.patch_bytes as f64);
        assert!(ratio > 20.0, "expected >20x delta reduction, got {ratio:.1}x");
        eprintln!(
            "FASTCDC_DELTA 65MB (+1MB insert shift): sig={sig_ms:.1}ms ({chunks} chunks), \
             plan={plan_ms:.1}ms, apply={apply_ms:.1}ms | reused={:.1}% | \
             patch={} B ({ratio:.1}x smaller!)",
            (stats.reused_bytes as f64 / stats.src_bytes as f64) * 100.0,
            stats.patch_bytes,
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn xxh3_and_blake3_smoke() {
        let data = b"vaulty-xxh3-blake3-check";
        let h1 = unsafe { vaulty_xxh3_64(data.as_ptr(), data.len()) };
        let h2 = unsafe { vaulty_xxh3_64(data.as_ptr(), data.len()) };
        assert_eq!(h1, h2);
        assert_ne!(h1, 0);

        let mut out = [0u8; 32];
        assert_eq!(unsafe { vaulty_blake3_buf(std::ptr::null(), 0, out.as_mut_ptr()) }, 0);
        assert_eq!(out[..4], [0xaf, 0x13, 0x49, 0xb9]); // known BLAKE3("") prefix
    }
}
