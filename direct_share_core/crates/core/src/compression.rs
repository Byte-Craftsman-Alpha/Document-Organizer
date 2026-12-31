//! Adaptive lossless compression selector with fast sampled entropy probing.
//! Zero external dependencies so Linux, Windows, and Android NDK compile identically.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum CompressionMode {
    None = 0,
    Lz4 = 1,
    Zstd = 2,
}

const PRE_COMPRESSED_EXTS: &[&str] = &[
    "jpg", "jpeg", "png", "webp", "heic", "heif", "avif", "gif",
    "mp4", "mkv", "mov", "webm", "avi", "m4v", "3gp",
    "mp3", "aac", "ogg", "opus", "flac", "m4a", "wav",
    "zip", "gz", "bz2", "7z", "rar", "xz", "zst", "lz4", "apk", "aab", "ipa",
    "pdf", "docx", "xlsx", "pptx", "epub", "woff2",
];

/// Returns true if the filename extension is typically already compressed.
pub fn is_pre_compressed_extension(file_name: &str) -> bool {
    let Some(ext) = file_name.rsplit('.').next() else {
        return false;
    };
    if ext.len() == file_name.len() {
        return false;
    }
    PRE_COMPRESSED_EXTS.contains(&ext.to_ascii_lowercase().as_str())
}

/// Fast sampled Shannon entropy estimate (bits/byte in `0.0..=8.0`).
/// Samples up to 3 × 4 KiB slices (head, middle, tail) in ~2–5 microseconds so
/// random, encrypted, or already-compressed payloads bail out immediately.
pub fn estimate_entropy_bits_per_byte(data: &[u8]) -> f32 {
    if data.is_empty() {
        return 0.0;
    }
    let mut counts = [0u32; 256];
    let sample_cap = 4096usize;
    let mut total = 0u32;

    if data.len() <= sample_cap * 3 {
        for &b in data {
            counts[b as usize] += 1;
        }
        total = data.len() as u32;
    } else {
        let offsets = [
            0usize,
            (data.len() / 2).saturating_sub(sample_cap / 2),
            data.len() - sample_cap,
        ];
        for off in offsets {
            for &b in &data[off..off + sample_cap] {
                counts[b as usize] += 1;
            }
            total += sample_cap as u32;
        }
    }

    let total_f = total as f32;
    let mut entropy = 0.0_f32;
    for &c in &counts {
        if c == 0 {
            continue;
        }
        let p = c as f32 / total_f;
        entropy -= p * p.log2();
    }
    entropy
}

/// Quick check whether a chunk is likely compressible (`entropy < 7.45 bits/byte`).
pub fn is_likely_compressible(data: &[u8]) -> bool {
    if data.len() < 256 {
        return false;
    }
    estimate_entropy_bits_per_byte(data) < 7.45
}

/// Selects the optimal lossless compression mode from file type, CPU count, and live link speed.
/// - Pre-compressed formats → `None`
/// - Ultra-fast links (`>= 220 MB/s`, e.g. USB 3.2 / fast Ethernet) → `None` (wire beats CPU)
/// - Fast/mid links (`>= 25 MB/s`) or low-core CPUs (`< 4`) → `Lz4` (~500–900 MB/s native!)
/// - Slower links (`< 25 MB/s`, e.g. 2.4 GHz Wi-Fi / hotspot) with `>= 4` cores → `Zstd` (max ratio / Zlib fallback)
pub fn select_compression(
    file_name: &str,
    logical_cores: usize,
    est_throughput_mbps: f64,
) -> CompressionMode {
    if is_pre_compressed_extension(file_name) {
        return CompressionMode::None;
    }
    if est_throughput_mbps >= 220.0 {
        return CompressionMode::None;
    }
    if est_throughput_mbps >= 25.0 || logical_cores < 4 {
        return CompressionMode::Lz4;
    }
    CompressionMode::Zstd
}

/// Pure-Rust, zero-dependency **LZ4 block** compressor (spec-compliant format).
/// Writes directly into `out` with zero heap allocation. Returns `Some(written)`
/// on success, or `None` immediately if output would exceed `out.len()`.
pub fn lz4_compress_block_into(input: &[u8], out: &mut [u8]) -> Option<usize> {
    if input.is_empty() {
        return Some(0);
    }
    // 16 KiB hash table (4096 entries × u32) fits entirely in L1 CPU cache.
    const HASH_BITS: usize = 12;
    const HASH_SIZE: usize = 1 << HASH_BITS;
    const MIN_MATCH: usize = 4;
    const LAST_LITERALS: usize = 5;
    const MF_LIMIT: usize = 12;

    let len = input.len();
    let mut op: usize = 0;

    if len < MF_LIMIT {
        return write_lz4_literals_into(out, op, input, 0, len);
    }

    let mut table = [0u32; HASH_SIZE];
    let mut ip: usize = 0;
    let mut anchor: usize = 0;
    let match_limit = len - LAST_LITERALS;
    let mflimit_pos = len - MF_LIMIT;

    #[inline(always)]
    fn read_u32(src: &[u8], i: usize) -> u32 {
        u32::from_le_bytes([src[i], src[i + 1], src[i + 2], src[i + 3]])
    }

    #[inline(always)]
    fn hash4(val: u32) -> usize {
        (val.wrapping_mul(2654435761) >> (32 - HASH_BITS)) as usize
    }

    while ip <= mflimit_pos {
        let mut match_pos: usize;
        let mut step: usize = 1;
        let mut find_match_attempts: usize = 1 << 6;
        loop {
            let v = read_u32(input, ip);
            let h = hash4(v);
            match_pos = table[h] as usize;
            table[h] = ip as u32;

            if ip > match_pos
                && (ip - match_pos) <= 0xFFFF
                && read_u32(input, match_pos) == v
            {
                break;
            }
            ip += step;
            step = find_match_attempts >> 6;
            find_match_attempts += 1;
            if ip > mflimit_pos {
                return write_lz4_literals_into(out, op, input, anchor, len - anchor);
            }
        }

        // Extend match backwards to catch earlier identical bytes inside literal run
        while ip > anchor && match_pos > 0 && input[ip - 1] == input[match_pos - 1] {
            ip -= 1;
            match_pos -= 1;
        }

        let lit_len = ip - anchor;
        let offset = (ip - match_pos) as u16;

        // Extend match forwards (safe up to match_limit)
        let mut m_end = ip + MIN_MATCH;
        let mut r_end = match_pos + MIN_MATCH;
        while m_end + 8 <= match_limit {
            let a = u64::from_le_bytes(input[m_end..m_end + 8].try_into().unwrap());
            let b = u64::from_le_bytes(input[r_end..r_end + 8].try_into().unwrap());
            if a != b {
                let diff = (a ^ b).trailing_zeros() as usize >> 3;
                m_end += diff;
                r_end += diff;
                break;
            }
            m_end += 8;
            r_end += 8;
        }
        while m_end < match_limit && input[m_end] == input[r_end] {
            m_end += 1;
            r_end += 1;
        }

        let match_len = m_end - ip - MIN_MATCH;
        if op >= out.len() {
            return None;
        }
        let token_idx = op;
        op += 1;

        let lit_nibble = lit_len.min(15) as u8;
        let match_nibble = match_len.min(15) as u8;
        out[token_idx] = (lit_nibble << 4) | match_nibble;

        if lit_len >= 15 {
            let mut rem = lit_len - 15;
            while rem >= 255 {
                if op >= out.len() {
                    return None;
                }
                out[op] = 255;
                op += 1;
                rem -= 255;
            }
            if op >= out.len() {
                return None;
            }
            out[op] = rem as u8;
            op += 1;
        }
        if op + lit_len + 2 > out.len() {
            return None;
        }
        out[op..op + lit_len].copy_from_slice(&input[anchor..anchor + lit_len]);
        op += lit_len;

        let off_bytes = offset.to_le_bytes();
        out[op] = off_bytes[0];
        out[op + 1] = off_bytes[1];
        op += 2;

        if match_len >= 15 {
            let mut rem = match_len - 15;
            while rem >= 255 {
                if op >= out.len() {
                    return None;
                }
                out[op] = 255;
                op += 1;
                rem -= 255;
            }
            if op >= out.len() {
                return None;
            }
            out[op] = rem as u8;
            op += 1;
        }

        ip = m_end;
        anchor = ip;
        if ip > mflimit_pos {
            break;
        }
        table[hash4(read_u32(input, ip - 2))] = (ip - 2) as u32;
    }

    write_lz4_literals_into(out, op, input, anchor, len - anchor)
}

#[inline]
fn write_lz4_literals_into(
    out: &mut [u8],
    mut op: usize,
    input: &[u8],
    start: usize,
    lit_len: usize,
) -> Option<usize> {
    if op >= out.len() {
        return None;
    }
    let token = lit_len.min(15) as u8;
    out[op] = token << 4;
    op += 1;
    if lit_len >= 15 {
        let mut rem = lit_len - 15;
        while rem >= 255 {
            if op >= out.len() {
                return None;
            }
            out[op] = 255;
            op += 1;
            rem -= 255;
        }
        if op >= out.len() {
            return None;
        }
        out[op] = rem as u8;
        op += 1;
    }
    if op + lit_len > out.len() {
        return None;
    }
    out[op..op + lit_len].copy_from_slice(&input[start..start + lit_len]);
    Some(op + lit_len)
}

/// Pure-Rust, zero-dependency **LZ4 block** compressor (spec-compliant format).
/// Returns compressed bytes (without frame header; caller stores original length).
pub fn lz4_compress_block(input: &[u8]) -> Vec<u8> {
    if input.is_empty() {
        return Vec::new();
    }
    let max_out = input.len() + (input.len() / 255) + 16;
    let mut out = vec![0u8; max_out];
    let n = lz4_compress_block_into(input, &mut out).expect("max_out always fits");
    out.truncate(n);
    out
}

/// Pure-Rust, bounds-checked, **zero-allocation** LZ4 block decompressor.
/// Writes directly into `out[..expected_len]` to eliminate extra heap copies.
pub fn lz4_decompress_block_into(
    input: &[u8],
    out: &mut [u8],
    expected_len: usize,
) -> Result<usize, &'static str> {
    if expected_len == 0 {
        return Ok(0);
    }
    if expected_len > 32 * 1024 * 1024 || expected_len > out.len() {
        return Err("LZ4 expected output exceeds safety limit");
    }
    let dst = &mut out[..expected_len];
    let mut ip = 0usize;
    let mut op = 0usize;
    let src_len = input.len();

    while ip < src_len {
        let token = input[ip];
        ip += 1;

        let mut lit_len = (token >> 4) as usize;
        if lit_len == 15 {
            loop {
                if ip >= src_len {
                    return Err("Truncated LZ4 literal length");
                }
                let s = input[ip];
                ip += 1;
                lit_len = lit_len.checked_add(s as usize).ok_or("LZ4 literal overflow")?;
                if s != 255 {
                    break;
                }
            }
        }

        let lit_end = ip.checked_add(lit_len).ok_or("LZ4 literal overflow")?;
        let next_op = op.checked_add(lit_len).ok_or("LZ4 literal overflow")?;
        if lit_end > src_len || next_op > expected_len {
            return Err("LZ4 literal out of bounds");
        }
        dst[op..next_op].copy_from_slice(&input[ip..lit_end]);
        ip = lit_end;
        op = next_op;

        if ip >= src_len {
            break;
        }
        if ip + 2 > src_len {
            return Err("Truncated LZ4 match offset");
        }
        let offset = u16::from_le_bytes([input[ip], input[ip + 1]]) as usize;
        ip += 2;
        if offset == 0 || offset > op {
            return Err("Invalid LZ4 match offset");
        }

        let mut match_len = (token & 0x0F) as usize;
        if match_len == 15 {
            loop {
                if ip >= src_len {
                    return Err("Truncated LZ4 match length");
                }
                let s = input[ip];
                ip += 1;
                match_len = match_len.checked_add(s as usize).ok_or("LZ4 match overflow")?;
                if s != 255 {
                    break;
                }
            }
        }
        match_len = match_len.checked_add(4).ok_or("LZ4 match overflow")?;

        let end_op = op.checked_add(match_len).ok_or("LZ4 match overflow")?;
        if end_op > expected_len {
            return Err("LZ4 match exceeds expected output");
        }

        let copy_start = op - offset;
        if offset == 1 {
            let fill_byte = dst[copy_start];
            dst[op..end_op].fill(fill_byte);
        } else if offset >= match_len {
            dst.copy_within(copy_start..copy_start + match_len, op);
        } else {
            for k in 0..match_len {
                dst[op + k] = dst[copy_start + k];
            }
        }
        op = end_op;
    }

    if op != expected_len {
        return Err("LZ4 decompressed length mismatch");
    }
    Ok(op)
}

/// Pure-Rust, bounds-checked **LZ4 block** decompressor (allocating helper).
pub fn lz4_decompress_block(input: &[u8], expected_len: usize) -> Result<Vec<u8>, &'static str> {
    if expected_len == 0 {
        return Ok(Vec::new());
    }
    if expected_len > 32 * 1024 * 1024 {
        return Err("LZ4 expected output exceeds safety limit");
    }
    let mut out = vec![0u8; expected_len];
    lz4_decompress_block_into(input, &mut out, expected_len)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_already_compressed_media() {
        assert_eq!(select_compression("video.mp4", 8, 5.0), CompressionMode::None);
        assert_eq!(select_compression("archive.zip", 8, 5.0), CompressionMode::None);
        assert_eq!(select_compression("photo.jpg", 8, 5.0), CompressionMode::None);
        assert_eq!(select_compression("doc.docx", 8, 5.0), CompressionMode::None);
    }

    #[test]
    fn compresses_text_adaptively_by_link_speed() {
        assert_eq!(select_compression("report.csv", 8, 5.0), CompressionMode::Zstd);
        assert_eq!(select_compression("report.csv", 2, 5.0), CompressionMode::Lz4);
        assert_eq!(select_compression("report.csv", 8, 80.0), CompressionMode::Lz4);
        assert_eq!(select_compression("report.csv", 8, 300.0), CompressionMode::None);
    }

    #[test]
    fn lz4_round_trip_compressible_and_overlapping_rle() {
        let cases: Vec<Vec<u8>> = vec![
            b"".to_vec(),
            b"abc".to_vec(),
            b"hello world".to_vec(),
            vec![0xAA; 100_000],
            "Vaulty Direct Share LZ4 lossless test payload, row=12345!\n".repeat(4000).into_bytes(),
            (0..50_000u32).map(|i| ((i.wrapping_mul(2654435761)) >> 24) as u8).collect(),
        ];
        for (idx, data) in cases.iter().enumerate() {
            let comp = lz4_compress_block(data);
            let dec = lz4_decompress_block(&comp, data.len()).expect("decompress");
            assert_eq!(&dec, data, "mismatch on case {idx}");
        }
        let text = "Vaulty JSON telemetry line {\"ok\":true,\"speed\":135.3}\n".repeat(2000);
        let comp = lz4_compress_block(text.as_bytes());
        assert!(comp.len() < text.len() / 5, "expected >5x ratio, got {} vs {}", comp.len(), text.len());
    }

    #[test]
    fn entropy_probe_distinguishes_text_from_random() {
        let text = "repeat this sentence over and over again for entropy test ".repeat(500);
        let random: Vec<u8> = (0..65536u32)
            .map(|i| {
                let mut x = i.wrapping_mul(0x9e3779b1);
                x ^= x >> 16;
                x = x.wrapping_mul(0x85ebca6b);
                x ^= x >> 13;
                (x & 0xFF) as u8
            })
            .collect();
        assert!(is_likely_compressible(text.as_bytes()));
        assert!(!is_likely_compressible(&random));
    }
}
