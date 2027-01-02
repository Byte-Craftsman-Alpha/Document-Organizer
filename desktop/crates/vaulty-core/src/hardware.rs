use crate::models::HardwareCapabilities;
use std::process::Command;
use sysinfo::System;

/// Probes real OS/CPU/RAM/GPU/Wi-Fi/USB/ADB hardware to maximize Direct Share speed
/// across Linux↔Linux, Windows↔Windows, Linux↔Windows, Linux↔Android, Windows↔Android.
pub fn detect_capabilities() -> HardwareCapabilities {
    let mut sys = System::new();
    sys.refresh_memory();
    sys.refresh_cpu_all();

    let cpu_cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4);
    let cpu_brand = sys
        .cpus()
        .first()
        .map(|c| c.brand().trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("{cpu_cores}-core CPU"));
    let total_ram_mb = sys.total_memory() / (1024 * 1024);
    let avail_ram_mb = sys.available_memory() / (1024 * 1024);

    let (has_aes_hw, has_avx2, has_sha_hw) = detect_crypto_isa();
    let mut isa_parts = Vec::new();
    if has_aes_hw {
        isa_parts.push(if cfg!(target_arch = "aarch64") {
            "ARMv8 AES"
        } else {
            "AES-NI"
        });
    }
    if has_avx2 {
        isa_parts.push("AVX2");
    }
    if has_sha_hw {
        isa_parts.push("SHA-NI");
    }
    let crypto_accel_label = if isa_parts.is_empty() {
        "Portable Rust Crypto".into()
    } else {
        format!("{} HW Accel", isa_parts.join(" + "))
    };

    let gpu_name = detect_gpu();
    let (wifi_standard, wifi_freq_mhz, wifi_link_mbps, ethernet_active) = detect_network_phy();
    let (usb_version, has_usb3) = detect_usb_controller();
    let adb_device_serial = detect_adb_device();
    let adb_connected = adb_device_serial.is_some();
    let (lan_addresses, usb_addresses) = detect_local_ipv4s();

    // Estimate realistic ceiling in MB/s for UI guidance & buffer auto-tuning.
    let wifi_mbps = if wifi_link_mbps > 0 {
        (wifi_link_mbps as f64) * 0.62 / 8.0
    } else if ethernet_active {
        112.0
    } else {
        35.0
    };
    let usb_mbps = if has_usb3 { 360.0 } else if adb_connected || !usb_addresses.is_empty() { 38.0 } else { 0.0 };
    let estimated_max_mbps = if adb_connected && !lan_addresses.is_empty() {
        (wifi_mbps + usb_mbps).max(38.0)
    } else if ethernet_active {
        wifi_mbps.max(100.0)
    } else {
        wifi_mbps.max(usb_mbps).max(25.0)
    };

    let multi_path = (adb_connected || !usb_addresses.is_empty()) && !lan_addresses.is_empty();
    let recommended_streams = if multi_path {
        6
    } else if has_usb3 || ethernet_active || wifi_link_mbps >= 400 {
        4
    } else {
        4
    };
    let recommended_inflight_mb = if total_ram_mb >= 8192 && (has_usb3 || ethernet_active) {
        32
    } else if total_ram_mb >= 4096 {
        16
    } else {
        8
    };
    let recommended_socket_buf_mb = if ethernet_active || has_usb3 || wifi_link_mbps >= 300 {
        8
    } else {
        4
    };

    let mut method_parts = Vec::new();
    if ethernet_active {
        method_parts.push("Ethernet");
    } else if wifi_link_mbps > 0 || !lan_addresses.is_empty() {
        method_parts.push(if wifi_freq_mhz >= 5000 {
            "5 GHz Wi-Fi"
        } else {
            "Wi-Fi LAN"
        });
    }
    if adb_connected {
        method_parts.push(if has_usb3 { "USB 3.0 ADB" } else { "USB ADB" });
    } else if !usb_addresses.is_empty() {
        method_parts.push("USB Tether");
    }
    if method_parts.is_empty() {
        method_parts.push("LAN / USB Ready");
    }

    HardwareCapabilities {
        os_name: if cfg!(target_os = "windows") {
            "Windows".into()
        } else if cfg!(target_os = "macos") {
            "macOS".into()
        } else {
            "Linux".into()
        },
        arch: std::env::consts::ARCH.into(),
        cpu_brand,
        cpu_cores,
        total_ram_mb,
        avail_ram_mb,
        has_aes_hw,
        has_avx2,
        has_sha_hw,
        crypto_accel_label,
        gpu_name,
        gpu_compositing_enabled: true,
        wifi_standard,
        wifi_freq_mhz,
        wifi_link_mbps,
        ethernet_active,
        usb_version,
        has_usb3,
        adb_connected,
        adb_device_serial,
        lan_addresses,
        usb_addresses,
        estimated_max_mbps,
        recommended_streams,
        recommended_chunk_bytes: 1024 * 1024, // Measured optimum: 1 MB on Rust DP v3.1
        recommended_inflight_mb,
        recommended_socket_buf_mb,
        recommended_method: method_parts.join(" + "),
    }
}

fn detect_crypto_isa() -> (bool, bool, bool) {
    #[cfg(any(target_arch = "x86", target_arch = "x86_64"))]
    {
        (
            std::is_x86_feature_detected!("aes") && std::is_x86_feature_detected!("pclmulqdq"),
            std::is_x86_feature_detected!("avx2"),
            std::is_x86_feature_detected!("sha"),
        )
    }
    #[cfg(target_arch = "aarch64")]
    {
        (
            std::arch::is_aarch64_feature_detected!("aes"),
            std::arch::is_aarch64_feature_detected!("neon"),
            std::arch::is_aarch64_feature_detected!("sha2"),
        )
    }
    #[cfg(not(any(target_arch = "x86", target_arch = "x86_64", target_arch = "aarch64")))]
    {
        (false, false, false)
    }
}

fn run_cmd(bin: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(bin).args(args).output().ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).to_string())
}

fn detect_gpu() -> String {
    #[cfg(target_os = "linux")]
    {
        if let Some(out) = run_cmd("lspci", &[]) {
            for line in out.lines() {
                if line.contains("VGA compatible controller")
                    || line.contains("3D controller")
                    || line.contains("Display controller")
                {
                    if let Some((_, rhs)) = line.split_once(": ") {
                        if let Some((_, gpu)) = rhs.split_once(": ") {
                            return gpu.trim().to_string();
                        }
                        return rhs.trim().to_string();
                    }
                }
            }
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Some(out) = run_cmd(
            "powershell",
            &[
                "-NoProfile",
                "-Command",
                "(Get-CimInstance Win32_VideoController | Select-Object -First 1 -ExpandProperty Name)",
            ],
        ) {
            let trimmed = out.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    "System GPU (Hardware Compositing)".into()
}

fn detect_network_phy() -> (String, u32, u32, bool) {
    let mut std_name = "Wi-Fi".to_string();
    let mut freq = 0u32;
    let mut link_mbps = 0u32;
    let mut eth = false;

    #[cfg(target_os = "linux")]
    {
        if let Ok(entries) = std::fs::read_dir("/sys/class/net") {
            for e in entries.flatten() {
                let name = e.file_name().to_string_lossy().to_string();
                let carrier = std::fs::read_to_string(e.path().join("carrier"))
                    .unwrap_or_default()
                    .trim()
                    == "1";
                if (name.starts_with("eth") || name.starts_with("en")) && carrier {
                    eth = true;
                }
                if (name.starts_with("wl")) && carrier {
                    if let Some(iw) = run_cmd("iw", &["dev", &name, "link"]) {
                        for line in iw.lines() {
                            let t = line.trim();
                            if let Some(rest) = t.strip_prefix("freq:") {
                                freq = rest
                                    .trim()
                                    .split('.')
                                    .next()
                                    .and_then(|s| s.parse().ok())
                                    .unwrap_or(0);
                            }
                            if let Some(rest) = t.strip_prefix("tx bitrate:") {
                                let num = rest
                                    .trim()
                                    .split_whitespace()
                                    .next()
                                    .and_then(|s| s.parse::<f64>().ok())
                                    .unwrap_or(0.0);
                                link_mbps = num.round() as u32;
                                std_name = if rest.contains("EHT") {
                                    "Wi-Fi 7".into()
                                } else if rest.contains("HE") {
                                    "Wi-Fi 6".into()
                                } else if rest.contains("VHT") || freq >= 5000 {
                                    "Wi-Fi 5".into()
                                } else {
                                    "Wi-Fi 4".into()
                                };
                            }
                        }
                    }
                }
            }
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Some(out) = run_cmd("netsh", &["wlan", "show", "interfaces"]) {
            for line in out.lines() {
                let l = line.trim();
                if l.starts_with("Radio type") {
                    if l.contains("802.11be") {
                        std_name = "Wi-Fi 7".into();
                    } else if l.contains("802.11ax") {
                        std_name = "Wi-Fi 6".into();
                    } else if l.contains("802.11ac") {
                        std_name = "Wi-Fi 5".into();
                    } else if l.contains("802.11n") {
                        std_name = "Wi-Fi 4".into();
                    }
                } else if l.starts_with("Transmit rate") || l.starts_with("Receive rate") {
                    if let Some((_, v)) = l.split_once(':') {
                        if let Some(n) = v.trim().split_whitespace().next().and_then(|s| s.parse::<f64>().ok()) {
                            link_mbps = link_mbps.max(n.round() as u32);
                        }
                    }
                } else if l.starts_with("Channel") {
                    if let Some((_, v)) = l.split_once(':') {
                        if let Ok(ch) = v.trim().parse::<u32>() {
                            if ch >= 36 {
                                freq = 5180;
                            } else if ch > 0 {
                                freq = 2412;
                            }
                        }
                    }
                }
            }
        }
        if let Some(out) = run_cmd(
            "powershell",
            &[
                "-NoProfile",
                "-Command",
                "Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' -and $_.NdisPhysicalMedium -eq 14 } | Select-Object -First 1 -ExpandProperty Name",
            ],
        ) {
            if !out.trim().is_empty() {
                eth = true;
            }
        }
    }

    (std_name, freq, link_mbps, eth)
}

fn detect_usb_controller() -> (String, bool) {
    #[cfg(target_os = "linux")]
    {
        if let Some(out) = run_cmd("lsusb", &[]) {
            if out.contains("3.2") || out.contains("20Gb") {
                return ("USB 3.2".into(), true);
            }
            if out.contains("3.0") || out.contains("3.1") || out.contains("xHCI") {
                return ("USB 3.0".into(), true);
            }
        }
        if let Ok(entries) = std::fs::read_dir("/sys/bus/usb/devices") {
            for e in entries.flatten() {
                if let Ok(spd) = std::fs::read_to_string(e.path().join("speed")) {
                    if let Ok(mbps) = spd.trim().parse::<u32>() {
                        if mbps >= 5000 {
                            return ("USB 3.0".into(), true);
                        }
                    }
                }
            }
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Some(out) = run_cmd(
            "powershell",
            &[
                "-NoProfile",
                "-Command",
                "Get-CimInstance Win32_USBController | Select-Object -ExpandProperty Name",
            ],
        ) {
            if out.contains("3.2") || out.contains("3.1") || out.contains("3.0") || out.contains("eXtensible") {
                return ("USB 3.0".into(), true);
            }
        }
    }
    ("USB 2.0".into(), false)
}

pub fn detect_adb_device() -> Option<String> {
    let out = run_cmd("adb", &["devices"])?;
    for line in out.lines().skip(1) {
        let mut parts = line.split_whitespace();
        let serial = parts.next()?;
        let state = parts.next()?;
        if state == "device" {
            return Some(serial.to_string());
        }
    }
    None
}

pub fn detect_local_ipv4s() -> (Vec<String>, Vec<String>) {
    let mut lan = Vec::new();
    let mut usb = Vec::new();

    #[cfg(target_os = "linux")]
    {
        if let Some(out) = run_cmd("ip", &["-4", "-o", "addr", "show", "up"]) {
            for line in out.lines() {
                let parts: Vec<&str> = line.split_whitespace().collect();
                if parts.len() < 4 {
                    continue;
                }
                let iface = parts[1].to_lowercase();
                let ip = parts[3].split('/').next().unwrap_or("").to_string();
                if ip.is_empty() || ip.starts_with("127.") || ip.starts_with("169.254.") {
                    continue;
                }
                if iface.contains("docker") || iface.contains("tun") || iface.contains("tailscale") || iface.contains("br-") || iface.contains("veth") {
                    continue;
                }
                if iface.contains("usb") || iface.contains("rndis") || iface.contains("ncm") || iface.contains("ecm") {
                    usb.push(ip);
                } else {
                    lan.push(ip);
                }
            }
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Some(out) = run_cmd("ipconfig", &[]) {
            let mut is_usb = false;
            for line in out.lines() {
                let l = line.trim();
                if l.ends_with(':') {
                    let low = l.to_lowercase();
                    is_usb = low.contains("rndis") || low.contains("usb") || low.contains("android");
                }
                if l.starts_with("IPv4 Address") {
                    if let Some((_, ip_raw)) = l.split_once(':') {
                        let ip = ip_raw.trim().replace("(Preferred)", "").trim().to_string();
                        if !ip.starts_with("127.") && !ip.starts_with("169.254.") && !ip.is_empty() {
                            if is_usb {
                                usb.push(ip);
                            } else {
                                lan.push(ip);
                            }
                        }
                    }
                }
            }
        }
    }

    if lan.is_empty() {
        // Portable UDP route-probe fallback (sends zero packets).
        if let Ok(sock) = std::net::UdpSocket::bind("0.0.0.0:0") {
            if sock.connect("8.8.8.8:80").is_ok() {
                if let Ok(addr) = sock.local_addr() {
                    let ip = addr.ip().to_string();
                    if !ip.starts_with("127.") && ip != "0.0.0.0" {
                        lan.push(ip);
                    }
                }
            }
        }
    }

    (lan, usb)
}

pub fn ensure_adb_forward(local_port: u16, remote_port: u16) -> bool {
    run_cmd(
        "adb",
        &[
            "forward",
            &format!("tcp:{local_port}"),
            &format!("tcp:{remote_port}"),
        ],
    )
    .is_some()
}

pub fn remove_adb_forward(local_port: u16) {
    let _ = run_cmd("adb", &["forward", "--remove", &format!("tcp:{local_port}")]);
}

pub fn ensure_adb_reverse(port: u16) -> bool {
    run_cmd("adb", &["reverse", &format!("tcp:{port}"), &format!("tcp:{port}")]).is_some()
}

pub fn remove_adb_reverse(port: u16) {
    let _ = run_cmd("adb", &["reverse", "--remove", &format!("tcp:{port}")]);
}
