//! Android platform adapter interface for Direct Share.
//!
//! Works alongside Android Kotlin/MethodChannel hooks:
//! - `android.os.Build.MODEL` for accurate device names (replaces `localhost`)
//! - `WifiManager.LocalOnlyHotspot` / Wi-Fi Direct (respecting OS permissions)
//! - Foreground service requirement for sustained background transfers
//! - Scoped storage safe destination (`Download/VaultyReceived` or app external dir)

use direct_share_core::schema::{CapabilityStatus, DeviceProfile, OperatingSystem, TransportKind};

pub fn probe_device_profile(device_id: String, model_name: String) -> DeviceProfile {
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);
    let transports = vec![TransportKind::WifiLan, TransportKind::UsbAdbTunnel];
    DeviceProfile {
        protocol_version: direct_share_core::PROTOCOL_VERSION,
        device_id,
        display_name: model_name.clone(),
        manufacturer: None,
        model: Some(model_name),
        os: OperatingSystem::Android,
        os_version: "android".to_string(),
        arch: std::env::consts::ARCH.to_string(),
        logical_cores: cores,
        physical_cores: None,
        total_memory_bytes: 0,
        available_memory_bytes: 0,
        available_storage_bytes: 0,
        wifi_status: CapabilityStatus::Available,
        usb_status: CapabilityStatus::Restricted, // requires USB Host permission or adb tunnel
        ethernet_status: CapabilityStatus::Unknown,
        ble_status: CapabilityStatus::Restricted, // requires BLUETOOTH_SCAN permission
        supported_transports: transports.clone(),
        available_transports: transports,
        estimated_max_mbps: 5.0, // conservative 2.4 GHz baseline until measured
        measurement_confidence: 0.5,
    }
}
