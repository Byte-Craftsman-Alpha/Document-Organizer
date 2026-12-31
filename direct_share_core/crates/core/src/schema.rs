//! Platform-independent schema models exchanged identically by Linux, Windows, and Android.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OperatingSystem {
    Linux,
    Windows,
    Android,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CapabilityStatus {
    Supported,
    Available,
    Negotiated,
    Measured,
    Unknown,
    Restricted,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TransportKind {
    WifiLan,
    WifiDirect,
    LocalHotspot,
    UsbDirect,
    UsbAdbTunnel,
    Ethernet,
    UsbEthernet,
    BleDiscovery,
}

#[derive(Debug, Clone)]
pub struct DeviceProfile {
    pub protocol_version: u8,
    pub device_id: String,
    pub display_name: String,
    pub manufacturer: Option<String>,
    pub model: Option<String>,
    pub os: OperatingSystem,
    pub os_version: String,
    pub arch: String,
    pub logical_cores: usize,
    pub physical_cores: Option<usize>,
    pub total_memory_bytes: u64,
    pub available_memory_bytes: u64,
    pub available_storage_bytes: u64,
    pub wifi_status: CapabilityStatus,
    pub usb_status: CapabilityStatus,
    pub ethernet_status: CapabilityStatus,
    pub ble_status: CapabilityStatus,
    pub supported_transports: Vec<TransportKind>,
    pub available_transports: Vec<TransportKind>,
    pub estimated_max_mbps: f64,
    pub measurement_confidence: f32,
}

#[derive(Debug, Clone)]
pub struct DiscoveryBeacon {
    pub protocol_version: u8,
    pub device_id: String,
    pub session_id: String,
    pub display_name: String,
    pub port: u16,
    pub is_receiving: bool,
    pub transports: Vec<TransportKind>,
    pub estimated_max_mbps: f64,
    pub expires_at_unix_ms: u64,
}

#[derive(Debug, Clone)]
pub struct QrSessionDescriptor {
    pub protocol_version: u8,
    pub session_id: String,
    pub public_key_fingerprint: String,
    pub endpoints: Vec<String>,
    pub transports: Vec<TransportKind>,
    pub expires_at_unix_ms: u64,
}

impl QrSessionDescriptor {
    pub fn is_expired(&self, now_unix_ms: u64) -> bool {
        now_unix_ms >= self.expires_at_unix_ms
    }
}

#[derive(Debug, Clone)]
pub struct ChunkMeta {
    pub transfer_id: String,
    pub file_id: String,
    pub index: u32,
    pub offset: u64,
    pub original_size: usize,
    pub transmitted_size: usize,
    pub compression: u8, // 0=none, 1=lz4, 2=zstd
    pub checksum_fnv64: u64,
    pub transport_id: u32,
    pub retry_count: u8,
}
