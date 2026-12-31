//! Linux platform adapter using non-privileged sysfs/std APIs.
//!
//! Does NOT assume root privileges or that NetworkManager is installed.

use direct_share_core::schema::{CapabilityStatus, DeviceProfile, OperatingSystem, TransportKind};
use std::fs;
use std::path::Path;

/// Detects whether any attached USB device negotiates SuperSpeed (>= 5000 Mbps).
pub fn detect_usb3_sysfs() -> bool {
    let dir = Path::new("/sys/bus/usb/devices");
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(_) => return false,
    };
    for entry in entries.flatten() {
        let speed_path = entry.path().join("speed");
        if let Ok(raw) = fs::read_to_string(speed_path) {
            if let Ok(mbps) = raw.trim().parse::<f64>() {
                if mbps >= 5000.0 {
                    return true;
                }
            }
        }
    }
    false
}

/// Builds a baseline Linux `DeviceProfile` using safe, unprivileged system reads.
pub fn probe_device_profile(device_id: String, display_name: String) -> DeviceProfile {
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);
    let has_usb3 = detect_usb3_sysfs();
    let mut transports = vec![TransportKind::WifiLan, TransportKind::Ethernet];
    if has_usb3 {
        transports.push(TransportKind::UsbDirect);
    }
    DeviceProfile {
        protocol_version: direct_share_core::PROTOCOL_VERSION,
        device_id,
        display_name,
        manufacturer: None,
        model: None,
        os: OperatingSystem::Linux,
        os_version: std::env::consts::OS.to_string(),
        arch: std::env::consts::ARCH.to_string(),
        logical_cores: cores,
        physical_cores: None,
        total_memory_bytes: 0,
        available_memory_bytes: 0,
        available_storage_bytes: 0,
        wifi_status: CapabilityStatus::Available,
        usb_status: if has_usb3 {
            CapabilityStatus::Measured
        } else {
            CapabilityStatus::Supported
        },
        ethernet_status: CapabilityStatus::Supported,
        ble_status: CapabilityStatus::Unknown,
        supported_transports: transports.clone(),
        available_transports: transports,
        estimated_max_mbps: if has_usb3 { 280.0 } else { 25.0 },
        measurement_confidence: 0.6,
    }
}
