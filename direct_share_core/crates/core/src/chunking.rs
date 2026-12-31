//! Adaptive streaming chunk size calculator bounded for 2-3 GB RAM devices.

/// Computes an optimal chunk size in bytes based on file size, free RAM,
/// estimated throughput, and number of active transports.
pub fn recommended_chunk_size(
    file_bytes: u64,
    available_ram_mb: u64,
    est_throughput_mbps: f64,
    active_transports: usize,
) -> usize {
    let base: usize = if file_bytes <= 4 * 1024 * 1024 {
        256 * 1024 // 256 KiB
    } else if file_bytes <= 64 * 1024 * 1024 {
        1024 * 1024 // 1 MiB
    } else if file_bytes <= 256 * 1024 * 1024 {
        4 * 1024 * 1024 // 4 MiB
    } else {
        8 * 1024 * 1024 // 8 MiB
    };

    let scaled = if est_throughput_mbps >= 150.0 {
        base.max(4 * 1024 * 1024)
    } else if est_throughput_mbps <= 10.0 && active_transports <= 1 {
        base.min(1024 * 1024)
    } else {
        base
    };

    // Keep in-flight memory strictly bounded on low-RAM phones.
    if available_ram_mb < 1024 {
        scaled.min(1024 * 1024)
    } else {
        scaled.min(8 * 1024 * 1024)
    }
}
