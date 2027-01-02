# Vaulty Desktop v0.5.0 (Rust + Tauri 2.0) — Rebuild & Multi-OS Release Report

**Date:** 2027-01-02  
**Commits:** `6e8f662` (full Rust + Tauri 2.0 rebuild & old desktop GUI removal), `74ba3fe` (crate entrypoint fix + Windows Ethernet detection)  
**Release:** [`v0.5.0-desktop.16`](https://github.com/Byte-Craftsman-Alpha/Document-Organizer/releases/tag/v0.5.0-desktop.16)  
**CI Run:** [`Multi-OS Build & Release` #53309530099](https://github.com/Byte-Craftsman-Alpha/Document-Organizer/actions/runs/53309530099) — **ALL 4 jobs `success`**

---

## 1. Old Desktop GUI Removal
Removed cleanly from the repository and local workspace:
- `vaulty/lib/main_desktop.dart`
- `vaulty/desktop_templates/` (old Flutter Windows runner template)
- `vaulty/native/` (old untracked desktop `.so`/`.dll` folder)
- `out/vaulty-linux*`, `out/vaulty-windows*` (old untracked Flutter desktop binaries)

Shared Rust engines (`direct_share_core/` and `vaulty/rust_chunker/`) remain intact and are statically linked by both Android (`.so`) and the new Tauri 2.0 Desktop app.

---

## 2. Architecture (`desktop/`)

| Layer | File(s) | Capabilities |
|---|---|---|
| **Core Rust Engine** | `desktop/crates/vaulty-core/src/{models,crypto_store,oauth,drive,hardware,vault_ops,transfer,lib}.rs` | Pure-Rust zero-GTK crate testable on any OS: AES-256-GCM owner-isolated encrypted cache, magic-byte file sniffing, salted App Lock PIN, Google Drive `appDataFolder` REST v3 client (`If-Match`, resumable upload, quota, offline cache fallback), Google OAuth 2.0 PKCE + loopback `127.0.0.1` server + token refresh, live hardware detection (CPU ISA `AES-NI`/`AVX2`/`SHA-NI`/`ARMv8 AES`, GPU, RAM, Wi-Fi 4/5/6/7, Ethernet, USB 2/3, ADB), full Direct Share engine statically linking **Rust Data Plane v3.1 + FastCDC delta sync** (`VT` v1, `X25519` + `HKDF-SHA256` + 6-digit SAS PIN, UDP `:45788`, TCP `:45789`, offline SVG QR codes, USB `adb forward`/`reverse` + LAN bonding, 2-way cancel attribution, pause/resume) |
| **Tauri 2.0 Shell** | `desktop/src-tauri/{Cargo.toml,tauri.conf.json,capabilities/default.json,src/main.rs,src/lib.rs}` | Thin IPC wrapper exposing 40 commands, live event streaming (`oauth-status`, `account-updated`, `transfer-snapshot`, `transfer-incoming`, `transfer-history-updated`), native file/save dialogs, OS external file open, and dedicated branded `oauth` `WebviewWindow` (`480×650`) |
| **Frontend UI** | `desktop/src/{index.html,styles.css,app.js,oauth.html,i18n.js,icons.js,vendor/*}` | Exact Vaulty Android design tokens (`#EDE9E2`, `#FDFBF7`, `#8C4843`, `#A9D8BE`, `#F0CB8E`, `#91463F`, dark mode, self-hosted `Public Sans` + `Noto Sans Devanagari`, zero CDN dependencies), EN/HI localization, Home, Documents (grid/list/filter), Search & Saved Searches, Upload (drag-drop + validation), Renewals & Alerts, Trash, Settings, Direct Share (QR blur→clear morph, New QR morph, 5-step pipeline stepper, AirDrop ripple, hardware inspector, transfer options), custom Google OAuth login window, App Lock gate |
| **Packaging** | `desktop/scripts/build_portable.sh`, `.github/workflows/release-multi-os.yml` | Builds single-file Windows portable `.exe` + NSIS Setup `.exe`, Linux `.AppImage` + self-extracting `.sh`, and Android arm64 APK |

> **Honest Hardware Acceleration Note:** Bulk transfer encryption/hashing/compression runs in native CPU vector instructions (`AES-NI`/`PCLMULQDQ`/`AVX2`/`SHA-NI`/`ARMv8 AES`), avoiding PCIe copy overhead, while the detected GPU accelerates UI compositing. Both are displayed transparently inside Direct Share's **Hardware details** dialog.

> **Honest Google OAuth Note:** Google blocks embedded WebViews (`Error 403: disallowed_useragent`), so Vaulty's customized `oauth` window manages Desktop OAuth client settings, live PKCE progress steps, and Local Private Vault selection while completing Google's consent screen securely in the system browser via `http://127.0.0.1:<port>/callback`. Note that Google requires a **Desktop app** OAuth client ID (configured right inside the OAuth window's settings drawer) to complete token exchange on Windows and Linux.

---

## 3. Published Artifacts & SHA-256 Checksums (`v0.5.0-desktop.16`)

| Asset | Size | SHA-256 | Local Check |
|---|---:|---|---|
| **`Vaulty-Desktop-windows-x64-portable.exe`** | 8.2 MB (`8,570,880 B`) | `377b4a1168213816b7b3d727be0e757a0ba7919482b455e711c2a1f08ea3ed87` | **Verified OK** (`out/b65-tauri-windows/`) |
| **`Vaulty-Desktop-windows-x64-Setup.exe`** | 3.1 MB (`3,229,549 B`) | `ec7b39133ee34cadcaff2b5e2a2b0254d913b54a253ed5967e7ee2a582df7ac7` | **Verified OK** (`out/b65-tauri-windows/`) |
| **`Vaulty-Desktop-linux-x64.AppImage`** | 84.5 MB (`88,582,648 B`) | `dde9ad34939b4cecfb5930e5b68194902b87f7c0a9b27c7689799f48aa062af2` | Published (download deferred on weak 2.4 GHz link) |
| **`Vaulty-Desktop-linux-x64.sh`** | 84.5 MB (`88,583,030 B`) | `3821831265a55a81ed29bde3814e9f47202d40b669571f9346bf275b28c92b52` | Published (download deferred on weak 2.4 GHz link) |
| **`Vaulty-android-arm64.apk`** | 38.1 MB (`39,929,129 B`) | `053fea6c375f02a44fc63ac665eb54fc4515cd614a92c874df4798d71fa96c08` | Published (`apksigner` verified) |
| **`Vaulty-source.zip`** | 16.1 MB (`16,872,022 B`) | `cb9aafb4fcc8989dc0b9ea6bf53f43350df6322f00ff72061ef073200f2f2d18` | Published |

---

## 4. Test & CI Verification

### Local (`Zorin OS`, `rustc 1.101.0`, `node v18.19.1`)
- `cargo test --manifest-path desktop/crates/vaulty-core/Cargo.toml`: **`9/9 passed` (`2.68s`, `0` warnings)**:
  - `encrypted_cache_isolates_owners_and_detects_tampering`
  - `magic_byte_sniffing_matches_android_rules`
  - `pkce_oauth_url_and_callback_validation`
  - `local_vault_crud_search_alerts_backup_and_lock`
  - `pairing_qr_svg_and_hardware_detection`
  - `session_crypto_matches_android_sas_and_aes_gcm`
  - `direct_share_loopback_dp_v31_round_trip` (`8 MB` encrypted DP v3.1 round-trip)
  - `direct_share_receiver_cancel_attributes_sender` (`Vaulty-RX` attribution verified)
  - `direct_share_auto_fastcdc_delta_sync_reuses_blocks` (`10 MB + 128 KB` shift, `>80%` reuse, byte-exact reconstruction)
- `node --check`: `app.js`, `icons.js`, `i18n.js`, and inline `oauth.html` script all passed.

### GitHub Actions (`53309530099`)
- `Build Windows (Rust + Tauri 2.0 Portable EXE & Setup EXE)`: **success** (`11m24s`)
- `Build Android (arm64 Release APK)`: **success** (`7m29s`)
- `Build Linux (Rust + Tauri 2.0 AppImage & .sh)`: **success** (`26m17s`)
- `Publish Multi-OS GitHub Release`: **success** (`38s`)

### Issues Caught & Fixed During Build
- Run `53308480824` caught `vaulty_desktop_lib::run()` vs `vaulty_desktop::run()` in `desktop/src-tauri/src/main.rs` (plus `unused_mut eth` on Windows in `hardware.rs`); fixed in `74ba3fe` with real Windows Ethernet detection via `Get-NetAdapter`.

---

## 5. Pending Live Hardware Checks
- **Linux AppImage runtime launch & screenshot proof:** Runtime `libwebkit2gtk-4.1.so.0` is present on Zorin OS, but downloading the 88.6 MB `.AppImage` stalled at 1.7 MB over the weak 2.4 GHz link (`-78 dBm`, `1.0 MBit/s` RX). Re-run once back on 5 GHz (or download directly from the release page).
- **Live `Linux Tauri Desktop ↔ SM_A217F` USB + LAN transfer test:** `adb devices -l` was empty during this session; plug in unlocked `SM_A217F` over USB to run cross-OS transfer benchmarks and capture proof screenshots.
