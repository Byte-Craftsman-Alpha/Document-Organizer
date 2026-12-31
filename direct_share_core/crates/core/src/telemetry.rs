//! Privacy-safe transfer telemetry and peer performance history (no personal filenames).

use crate::schema::TransportKind;

#[derive(Debug, Clone)]
pub struct TransferBenchmarkRecord {
    pub peer_device_id: String,
    pub transport: TransportKind,
    pub avg_mbps: f64,
    pub peak_mbps: f64,
    pub duration_ms: u64,
    pub retry_count: u32,
    pub optimal_chunk_bytes: usize,
    pub succeeded: bool,
    pub recorded_at_unix_ms: u64,
}
