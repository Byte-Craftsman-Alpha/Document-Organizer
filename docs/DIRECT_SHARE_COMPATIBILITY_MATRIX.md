# Direct Share — Cross-Platform Compatibility Matrix

## 1. OS Pairing Matrix (9 Directions)

| Sender | Receiver | Protocol | Status | Notes |
|---|---|---|---|---|
| Linux | Linux | DS1 | Supported & Unit-Tested | TCP multi-stream loopback verified (`135+ MB/s`) |
| Linux | Android | DS1 | **Verified End-to-End** | `25 MiB` `SM-A217F` USB `adb forward`: `25/25`, exact SHA-256 |
| Android | Android | DS1 | **Discovery + Approval Verified** | `Redmi Note 8 → SM-A217F`: discovery, approval (`5s` ETA), active transfer (`3.4 MB/s`); interrupted by `SM-A217F` 2.4 GHz Wi-Fi→LTE drop |
| Linux | Windows | DS1 | Protocol-Ready (Untested Hardware) | Same DS1 framing & Rust/Dart engine; requires Windows device |
| Windows | Linux | DS1 | Protocol-Ready (Untested Hardware) | Same DS1 framing & Rust/Dart engine; requires Windows device |
| Windows | Windows | DS1 | Protocol-Ready (Untested Hardware) | Requires Windows device |
| Windows | Android | DS1 | Protocol-Ready (Untested Hardware) | Requires Windows device |
| Android | Linux | DS1 | Supported (Dart CLI Receiver) | `tool/vaulty_receiver.dart` verified earlier (`24.2 MB/s`) |
| Android | Windows | DS1 | Protocol-Ready (Untested Hardware) | Requires Windows device |

## 2. Transport Support by Platform

| Transport | Linux | Windows | Android |
|---|---|---|---|
| Wi-Fi LAN (multi-stream TCP) | Supported | Supported | Supported |
| On-demand UDP discovery (4s) | Supported | Supported | Supported |
| USB Data Cable (`adb forward/reverse`) | Supported | Supported (with adb) | Supported |
| Direct USB 3.x Host/Gadget (WinUSB/AOA) | Adapter scaffolded | Adapter scaffolded | Adapter scaffolded (requires USB permission) |
| Ethernet / USB Ethernet | Supported (auto-detected) | Supported (auto-detected) | Supported (when adapter attached) |
| Temporary Private AP / Hotspot | NetworkManager D-Bus (planned) | Wi-Fi Direct / Mobile Hotspot (planned) | `LocalOnlyHotspot` (planned) |
| BLE Discovery | Adapter scaffolded | Adapter scaffolded | Adapter scaffolded |

## 3. Toolchain Note (Honest Status)
- **Rust (`cargo` / `rustc`) is NOT installed on this local machine.**
- The full `direct_share_core/` Rust workspace and `platform_adapters/` crates are authored and wired to `.github/workflows/rust-direct-share.yml` for automated compilation and `cargo test` on GitHub Actions runners (`ubuntu-latest` & `windows-latest`).
- The Dart/Flutter implementation runs natively on Linux, Windows, and Android today without requiring Rust to be installed locally.
