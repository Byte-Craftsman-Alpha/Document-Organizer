//! Windows platform adapter interface for Direct Share.
//!
//! Documents and isolates Windows-specific APIs:
//! - WLAN API (`wlanapi.dll`) / `Windows.Devices.WiFi`
//! - `Windows.Devices.Enumeration` / `Windows.Devices.Bluetooth`
//! - `WinUSB` / `Windows.Devices.Usb`
//! - Wi-Fi Direct / Mobile Hotspot (explicit user consent required)
//! - Never silently modifies Windows Firewall rules.

use direct_share_core::schema::{CapabilityStatus, DeviceProfile, OperatingSystem, TransportKind};

pub fn probe_device_profile(device_id: String, display_name: String) -> DeviceProfile {
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);
    let transports = vec![TransportKind::WifiLan, TransportKind::Ethernet];
    DeviceProfile {
        protocol_version: direct_share_core::PROTOCOL_VERSION,
        device_id,
        display_name,
        manufacturer: None,
        model: None,
        os: OperatingSystem::Windows,
        os_version: std::env::consts::OS.to_string(),
        arch: std::env::consts::ARCH.to_string(),
        logical_cores: cores,
        physical_cores: None,
        total_memory_bytes: 0,
        available_memory_bytes: 0,
        available_storage_bytes: 0,
        wifi_status: CapabilityStatus::Available,
        usb_status: CapabilityStatus::Restricted, // requires WinUSB driver or adb tunnel
        ethernet_status: CapabilityStatus::Supported,
        ble_status: CapabilityStatus::Unknown,
        supported_transports: transports.clone(),
        available_transports: transports,
        estimated_max_mbps: 25.0,
        measurement_confidence: 0.4,
    }
}
