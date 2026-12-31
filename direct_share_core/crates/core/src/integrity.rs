//! Cross-platform filename sanitizer protecting Linux, Windows, and Android filesystems.

const WINDOWS_RESERVED: &[&str] = &[
    "CON", "PRN", "AUX", "NUL",
    "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
    "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];

pub fn sanitize_filename(raw: &str) -> String {
    // Strip directory components from both POSIX and Windows paths.
    let leaf = raw.rsplit(['/', '\\']).next().unwrap_or("file");
    let mut cleaned: String = leaf
        .chars()
        .map(|c| {
            if c.is_control() || matches!(c, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*') {
                '_'
            } else {
                c
            }
        })
        .collect();

    cleaned = cleaned.trim().trim_end_matches('.').to_string();
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        cleaned = "vaulty_received_file".to_string();
    }

    let stem = cleaned.split('.').next().unwrap_or("").to_ascii_uppercase();
    if WINDOWS_RESERVED.contains(&stem.as_str()) {
        cleaned = format!("_{cleaned}");
    }

    // Limit to 240 UTF-8 bytes without splitting multi-byte characters.
    while cleaned.len() > 240 {
        cleaned.pop();
    }
    cleaned
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_traversal_and_reserved_names() {
        assert_eq!(sanitize_filename("../../etc/passwd"), "passwd");
        assert_eq!(sanitize_filename("C:\\Windows\\CON.txt"), "_CON.txt");
        assert_eq!(sanitize_filename("bad:name?.pdf"), "bad_name_.pdf");
    }
}
