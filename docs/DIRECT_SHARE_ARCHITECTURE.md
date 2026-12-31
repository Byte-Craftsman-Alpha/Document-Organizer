# Direct Share — Cross-Platform Architecture

## 1. Overview
**Direct Share** is Vaulty's cross-platform, multi-transport, lossless file-sharing system targeting **Linux**, **Windows**, and **Android**. Any two devices running any combination of these operating systems communicate using the same versioned wire protocol (`DS1`), capability schema, security handshake, and transfer state machine.

## 2. Layered Architecture

```mermaid
flowchart TD
    UI["Layer A: Vaulty Flutter UI\n(Existing M3 theme, AppCard, AppButton, StatusPill, StatBar)"]
    BRIDGE["FFI / MethodChannel Bridge\n(dart:ffi to direct_share_core + fallback Dart engine)"]
    CORE["Layer B: Shared Rust Core (direct_share_core/)\nprotocol | schema | capability_cache | crypto | compression\nchunking | scheduler | transfer_fsm | integrity | telemetry | error"]
    ADAPT["Layer C: Platform Adapters (platform_adapters/)\nlinux/ | windows/ | android/"]
    TRANS["Layer D: Transports\nWi-Fi LAN | USB (2.0/3.x) | Ethernet | USB Ethernet | BLE discovery"]

    UI --> BRIDGE
    BRIDGE --> CORE
    CORE --> ADAPT
    ADAPT --> TRANS
```

## 3. Repository Layout

```text
direct_share_core/
├── Cargo.toml                  # Workspace root
├── crates/
│   └── core/
│       ├── Cargo.toml
│       └── src/
│           ├── lib.rs          # Public API + C-FFI exports
│           ├── error.rs        # Structured DirectShareError
│           ├── schema.rs       # DeviceProfile, CapabilityStatus, Manifest, ChunkMeta
│           ├── protocol.rs     # Versioned DS1 frame codec + validation
│           ├── state.rs        # 25-state TransferState FSM + transition rules
│           ├── capability_cache.rs # Versioned persistent hardware cache
│           ├── crypto.rs       # Session nonce, replay window, BLAKE3/SHA-256 hooks
│           ├── compression.rs  # Adaptive Zstd / LZ4 / None selector
│           ├── chunking.rs     # Streaming adaptive chunk sizing
│           ├── scheduler.rs    # Multi-transport scheduler + timeout rescue
│           ├── integrity.rs    # Safe filename sanitizer + path traversal guard
│           └── telemetry.rs    # Performance history + transfer metrics
└── platform_adapters/
    ├── linux/                  # sysfs/NetworkManager D-Bus adapter
    ├── windows/                # WLAN/WinUSB/Firewall capability adapter
    └── android/                # LocalOnlyHotspot/WifiDirect/Build.MODEL adapter
```

## 4. Non-Negotiable Design Preservation
Direct Share reuses Vaulty's existing components exclusively (`AppPage`, `AppCard`, `AppButton`, `AppIconButton`, `AppChip`, `StatusPill`, `StatBar`, `SectionHeader`, `notice`, and tokens in `lib/core/theme/`). No unrelated screen is redesigned.
