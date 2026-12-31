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
