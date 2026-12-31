//! Adaptive compression selector (avoids wasting CPU on already-compressed media).

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum CompressionMode {
    None = 0,
    Lz4 = 1,
    Zstd = 2,
}

const PRE_COMPRESSED_EXTS: &[&str] = &[
    "jpg", "jpeg", "png", "webp", "heic", "avif", "gif",
    "mp4", "mkv", "mov", "webm", "avi",
    "mp3", "aac", "ogg", "opus", "flac", "m4a",
    "zip", "gz", "7z", "rar", "xz", "zst", "apk", "pdf",
];

/// Selects the optimal compression mode from file type, CPU count, and network speed.
pub fn select_compression(
    file_name: &str,
    logical_cores: usize,
    est_throughput_mbps: f64,
) -> CompressionMode {
    let ext = file_name
        .rsplit('.')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if PRE_COMPRESSED_EXTS.contains(&ext.as_str()) {
        return CompressionMode::None;
    }
    // On ultra-fast USB 3.0 / Gigabit links, prefer zero-overhead or LZ4.
    if est_throughput_mbps >= 120.0 {
        return CompressionMode::None;
    }
    if est_throughput_mbps >= 25.0 || logical_cores < 4 {
        return CompressionMode::Lz4;
    }
    CompressionMode::Zstd
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_already_compressed_media() {
        assert_eq!(select_compression("video.mp4", 8, 5.0), CompressionMode::None);
        assert_eq!(select_compression("archive.zip", 8, 5.0), CompressionMode::None);
        assert_eq!(select_compression("photo.jpg", 8, 5.0), CompressionMode::None);
    }

    #[test]
    fn compresses_text_on_slow_wifi() {
        assert_eq!(select_compression("report.csv", 8, 5.0), CompressionMode::Zstd);
        assert_eq!(select_compression("report.csv", 2, 5.0), CompressionMode::Lz4);
    }
}
